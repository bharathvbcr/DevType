import AppKit
import ExpanderEngine

// MARK: - Overview model

/// What the Permissions tab shows for the capabilities the app layer renders itself, decided
/// without AppKit or TCC. Voice permissions keep their own rules in `VoicePermissionsSectionView`,
/// which Setup and Permission Recovery share.
struct PermissionOverviewModel: Equatable {
    enum Item: Equatable, CaseIterable {
        case accessibility
        case inputMonitoring
        case postEvents
        case openAtLogin

        /// `nil` for the login item, which is not a privacy permission.
        var permissionKind: PermissionKind? {
            switch self {
            case .accessibility: return .accessibility
            case .inputMonitoring: return .inputMonitoring
            case .postEvents: return .postEvent
            case .openAtLogin: return nil
            }
        }
    }

    enum Requirement: Equatable {
        case required
        case recommended
        case optional
    }

    enum Status: Equatable {
        case granted
        case missing
        case off
        case waitingForApproval
    }

    enum Action: Equatable {
        case request(PermissionKind)
        case openSettings(PermissionKind)
        /// macOS can keep a new grant from the process that was running when the switch was turned on.
        case relaunch(PermissionKind)
        case turnOnLoginItem
        case openLoginItems
    }

    struct Row: Equatable {
        let item: Item
        let status: Status
        let requirement: Requirement
        /// The action most likely to work in this state, or `nil` when there is nothing to do.
        let action: Action?
        /// A second way out, when the state does not say which one is needed.
        var secondaryAction: Action?
    }

    enum Summary: Equatable {
        case ready
        case missing([PermissionKind])
        case tapFailed
        case insertionLimited
    }

    let rows: [Row]
    let summary: Summary

    /// - Parameters:
    ///   - requested: permissions already asked for here. macOS shows most prompts only once, so
    ///     after one attempt System Settings is the action that works.
    ///   - awaitingRelaunch: permissions still missing after a trip to System Settings from here.
    ///     The switch may already be on, so a relaunch leads and System Settings stays available.
    ///   - canRegisterLoginItem: false for a copy outside Applications, because a login item would
    ///     point at a path that is about to move.
    init(
        snapshot: PermissionSnapshot,
        display: EngineDisplayStatus,
        loginItem: LoginItemState,
        canRegisterLoginItem: Bool,
        requested: Set<PermissionKind> = [],
        awaitingRelaunch: Set<PermissionKind> = []
    ) {
        func core(_ item: Item, _ kind: PermissionKind, granted: Bool, _ requirement: Requirement) -> Row {
            guard !granted else {
                return Row(item: item, status: .granted, requirement: requirement, action: nil)
            }
            if awaitingRelaunch.contains(kind) {
                return Row(
                    item: item,
                    status: .missing,
                    requirement: requirement,
                    action: .relaunch(kind),
                    secondaryAction: .openSettings(kind)
                )
            }
            return Row(
                item: item,
                status: .missing,
                requirement: requirement,
                action: requested.contains(kind) ? .openSettings(kind) : .request(kind)
            )
        }

        let login: Row
        switch loginItem {
        case .enabled:
            login = Row(item: .openAtLogin, status: .granted, requirement: .optional, action: nil)
        case .requiresApproval:
            login = Row(
                item: .openAtLogin,
                status: .waitingForApproval,
                requirement: .optional,
                action: .openLoginItems
            )
        case .disabled, .notFound:
            login = Row(
                item: .openAtLogin,
                status: .off,
                requirement: .optional,
                action: canRegisterLoginItem ? .turnOnLoginItem : nil
            )
        }

        rows = [
            core(.accessibility, .accessibility, granted: snapshot.canUseAX, .required),
            core(.inputMonitoring, .inputMonitoring, granted: snapshot.canListenTap, .required),
            core(.postEvents, .postEvent, granted: snapshot.canPostEvents, .recommended),
            login
        ]

        let blocking = rows.filter { $0.requirement == .required && $0.status == .missing }
        if !blocking.isEmpty {
            summary = .missing(blocking.compactMap(\.item.permissionKind))
        } else if display == .tapFailed {
            summary = .tapFailed
        } else if snapshot.isDegradedInject {
            summary = .insertionLimited
        } else {
            summary = .ready
        }
    }

    func row(_ item: Item) -> Row? { rows.first { $0.item == item } }
}

// MARK: - Permissions

/// Everything macOS lets DevType do, in one place: what is allowed, what is missing, and the one
/// step that fixes it. Permission Recovery stays the place for diagnosing a grant that will not
/// take.
final class PermissionsPreferencesViewController: PreferencesPaneViewController {
    typealias SettingsOpener = (_ kind: PermissionKind, _ completion: @escaping (_ didOpen: Bool) -> Void) -> Void

    static let liveRequest: (PermissionKind) -> Void = { kind in
        switch kind {
        // The coordinator remembers these two requests, so it can recommend a relaunch when macOS
        // keeps the grant from this process. Noting a result also refreshes it.
        case .accessibility:
            let result = PermissionRequester.shared.requestAccessibility()
            PermissionCoordinator.shared.noteAccessibilityRequestResult(preflightGranted: result.preflightGranted)
        case .inputMonitoring:
            let result = PermissionRequester.shared.requestInputMonitoring()
            PermissionCoordinator.shared.noteListenRequestResult(preflightGranted: result.preflightGranted)
        case .postEvent:
            PermissionRequester.shared.requestPostEvent()
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
        case .microphone, .speechRecognition: break // Asked for by the voice section.
        }
    }

    private struct RowViews {
        let view: PermissionRowView
        let button: CapsuleButton
        let secondaryButton: CapsuleButton

        var buttons: [CapsuleButton] { [button, secondaryButton] }
    }

    /// A permission changed while this tab was in front, so status shown elsewhere is stale.
    var onPermissionStateChanged: (() -> Void)?

    private let snapshotProvider: () -> PermissionSnapshot
    private let displayProvider: (PermissionSnapshot) -> EngineDisplayStatus
    private let voiceStatusProvider: () -> VoicePermissionStatus
    private let requestHandler: (PermissionKind) -> Void
    private let settingsOpener: SettingsOpener
    private let loginItem: LoginItemControlling
    /// The last answer from macOS, so that status refreshes do not wait on another process.
    private var loginItemState: LoginItemState?
    private let canRegisterLoginItem: Bool
    private let relaunchHandler: () -> Bool
    private let noteStillDeniedAfterSettings: (Set<PermissionKind>) -> Void
    private let isAppActive: () -> Bool
    private let announce: (String) -> Void
    private let openRecovery: () -> Void
    private let openSetup: () -> Void
    private let openDiagnostics: () -> Void

    private let voiceSection: VoicePermissionsSectionView
    private let summaryLabel = AutoWrappingLabel()
    private let feedbackLabel = AutoWrappingLabel()
    private let loginFeedbackLabel = AutoWrappingLabel()
    private var rowViews: [PermissionOverviewModel.Item: RowViews] = [:]
    private var requested: Set<PermissionKind> = []
    /// Permissions whose System Settings pane was opened from here since DevType was last active.
    private var openedSettings: Set<PermissionKind> = []
    private var awaitingRelaunch: Set<PermissionKind> = []
    /// What VoiceOver was last told about each row, or what the row showed when it came into view.
    private var spokenStatuses: [PermissionOverviewModel.Item: PermissionOverviewModel.Status] = [:]
    /// The permission `feedbackLabel` is about, so the text goes away once it is granted.
    private var feedbackKind: PermissionKind?
    private(set) var model: PermissionOverviewModel?

    /// Grants land while System Settings is in front, without DevType becoming active.
    private lazy var liveRefresh = PermissionLiveRefreshController(
        isVisible: { [weak self] in self?.isShown == true },
        signatureProvider: { [weak self] in self?.liveSignature() ?? "" },
        onSignatureChanged: { [weak self] in
            self?.refreshPermissions()
            self?.onPermissionStateChanged?()
        }
    )

    init(
        snapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        displayProvider: @escaping (PermissionSnapshot) -> EngineDisplayStatus = { snapshot in
            EngineDisplayStatus.resolve(
                snapshot: snapshot,
                isTapRunning: EventTapEngine.shared.isTapRunning,
                isEnabled: EventTapEngine.shared.isEnabled,
                isSecureInputActive: EventTapEngine.shared.isSecureInputActive,
                hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
            )
        },
        voiceStatusProvider: @escaping () -> VoicePermissionStatus = { VoicePermissionStatus.live() },
        voiceRequestHandler: @escaping VoicePermissionsSectionView.RequestHandler
            = VoicePermissionsSectionView.liveRequest,
        requestHandler: @escaping (PermissionKind) -> Void = PermissionsPreferencesViewController.liveRequest,
        settingsOpener: @escaping SettingsOpener = { kind, completion in
            SettingsDeepLinker.shared.open(for: kind) { completion($0.didOpen) }
        },
        loginItem: LoginItemControlling = LoginItemController.shared,
        canRegisterLoginItem: Bool = ProcessIdentity.shared.isInstalledAtPreferredPath,
        relaunchHandler: @escaping () -> Bool = { AppRelauncher.relaunch() },
        noteStillDeniedAfterSettings: @escaping (Set<PermissionKind>) -> Void = {
            PermissionCoordinator.shared.noteStillDeniedAfterSettings($0)
        },
        isAppActive: @escaping () -> Bool = { NSApplication.shared.isActive },
        announce: @escaping (String) -> Void = { DevTypeAccessibility.announce($0) },
        openRecovery: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
        },
        openSetup: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openOnboarding(nil)
        },
        openDiagnostics: @escaping () -> Void = {
            (NSApp.delegate as? AppDelegate)?.openDiagnostics(nil)
        }
    ) {
        self.snapshotProvider = snapshotProvider
        self.displayProvider = displayProvider
        self.voiceStatusProvider = voiceStatusProvider
        self.requestHandler = requestHandler
        self.settingsOpener = settingsOpener
        self.loginItem = loginItem
        self.canRegisterLoginItem = canRegisterLoginItem
        self.relaunchHandler = relaunchHandler
        self.noteStillDeniedAfterSettings = noteStillDeniedAfterSettings
        self.isAppActive = isAppActive
        self.announce = announce
        self.openRecovery = openRecovery
        self.openSetup = openSetup
        self.openDiagnostics = openDiagnostics
        self.voiceSection = VoicePermissionsSectionView(
            statusProvider: voiceStatusProvider,
            requestHandler: voiceRequestHandler,
            showsHeader: false,
            emphasizesRequests: false, // Only the first permission expansion needs stands out here.
            isAppActive: isAppActive,
            context: {
                VoicePermissionsSectionView.EngineContext(
                    engine: VoicePreferences.transcriptionEngine,
                    liveRecognitionRequested: VoicePreferences.liveDeliveryMode.usesLiveRecognition
                )
            }
        )
        super.init()
        voiceSection.onOpenSettings = { [weak self] kind in self?.openSettings(for: kind) }
        voiceSection.onRequestFinished = announce
        voiceSection.onStatusChanged = announce
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func build(into stack: NSStackView) {
        summaryLabel.dtBindFont(style: .callout, weight: .medium)
        summaryLabel.textColor = DevTypeTheme.textPrimary
        for label in [feedbackLabel, loginFeedbackLabel] {
            label.dtBindFont(style: .caption2)
            label.textColor = DevTypeTheme.textSecondary
            label.isHidden = true
        }

        let coreCard = makeCard(title: loc.s("prefs.permissions.core"), symbol: "text.cursor")
        stackRows(
            in: coreCard,
            views: [
                summaryLabel,
                HairlineView(),
                makeRow(.accessibility, symbol: "accessibility"),
                HairlineView(),
                makeRow(.inputMonitoring, symbol: "keyboard"),
                HairlineView(),
                makeRow(.postEvents, symbol: "cursorarrow.rays"),
                feedbackLabel
            ]
        )

        let voiceCard = makeCard(title: loc.s("prefs.permissions.voice"), symbol: "waveform.and.mic")
        let voiceHint = makeHint(loc.s("permission.voice.hint"))
        stackRows(in: voiceCard, views: [voiceHint, voiceSection])

        let startupCard = makeCard(title: loc.s("prefs.permissions.startup"), symbol: "sunrise")
        stackRows(in: startupCard, views: [makeRow(.openAtLogin, symbol: "power"), loginFeedbackLabel])

        let helpCard = makeCard(title: loc.s("prefs.permissions.help"), symbol: "questionmark.circle")
        let helpButtons = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("menu.recovery"),
                symbol: "checkmark.shield",
                style: .secondary,
                target: self,
                action: #selector(openRecoveryTapped)
            ),
            CapsuleButton(
                title: loc.s("menu.setupWizard"),
                symbol: "wand.and.stars",
                style: .secondary,
                target: self,
                action: #selector(openSetupTapped)
            ),
            CapsuleButton(
                title: loc.s("menu.diagnostics"),
                symbol: "waveform.path.ecg",
                style: .secondary,
                target: self,
                action: #selector(openDiagnosticsTapped)
            )
        ])
        stackInCard(helpCard, views: [helpButtons, makeHint(loc.s("prefs.permissions.help.hint"))])

        let cards = [coreCard, voiceCard, startupCard, helpCard]
        for card in cards { stack.addArrangedSubview(card) }
        pinWidth(of: cards, to: stack)
    }

    private func makeHint(_ text: String) -> NSTextField {
        let hint = DevTypeTheme.makeLabel(
            text,
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false
        return hint
    }

    private func makeRow(_ item: PermissionOverviewModel.Item, symbol: String) -> PermissionRowView {
        let button = makeRowButton()
        let secondaryButton = makeRowButton()
        let row = PermissionRowView(
            symbol: symbol,
            title: "",
            description: "",
            buttons: [button, secondaryButton]
        )
        rowViews[item] = RowViews(view: row, button: button, secondaryButton: secondaryButton)
        return row
    }

    private func makeRowButton() -> CapsuleButton {
        CapsuleButton(title: "", style: .secondary, target: self, action: #selector(rowActionTapped(_:)))
    }

    /// `stackInCard` leaves unknown view types at their own width; a permission row and a hairline
    /// need the card's.
    private func stackRows(in card: GlassCardView, views: [NSView]) {
        for view in views { view.translatesAutoresizingMaskIntoConstraints = false }
        stackInCard(card, views: views)
        for view in views {
            guard let stack = view.superview else { continue }
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    // MARK: - Refresh

    override var refreshesOnSelect: Bool { true }

    /// Re-reads everything, the login item included: on open, on select and when the app activates.
    override func reload() {
        guard isViewLoaded else { return }
        loginItemState = loginItem.state
        refreshPermissions()
    }

    override func didSelect() {
        guard view.window != nil else { return }
        startLiveRefresh()
    }

    func startLiveRefresh() {
        liveRefresh.start()
    }

    func stopLiveRefresh() {
        liveRefresh.stop()
    }

    var isLiveRefreshRunningForTesting: Bool { liveRefresh.isRunning }

    /// Re-reads every permission and keeps the login item as `reload()` last read it. Runs on each
    /// status change, and is safe to call while the tab is hidden.
    func refreshPermissions() {
        guard isViewLoaded else { return }
        let loginItemState = self.loginItemState ?? loginItem.state
        self.loginItemState = loginItemState
        let snapshot = snapshotProvider()
        let model = PermissionOverviewModel(
            snapshot: snapshot,
            display: displayProvider(snapshot),
            loginItem: loginItemState,
            canRegisterLoginItem: canRegisterLoginItem,
            requested: requested,
            awaitingRelaunch: awaitingRelaunch
        )
        self.model = model
        let granted = Set(model.rows.filter { $0.status == .granted }.compactMap(\.item.permissionKind))
        openedSettings.subtract(granted)
        awaitingRelaunch.subtract(granted)

        summaryLabel.stringValue = summaryText(model.summary)
        let focused = focusedActionButton()
        // One strong button at a time: the first thing text expansion still needs.
        let firstRequired = model.rows.first { $0.requirement == .required && $0.status == .missing }?.item
        for row in model.rows { render(row, isEmphasized: row.item == firstRequired) }
        voiceSection.refresh()
        if let focused { moveFocus(from: focused) }
        announceStatusChanges(in: model)
        if let feedbackKind,
           !model.rows.contains(where: { $0.item.permissionKind == feedbackKind && $0.status == .missing }) {
            showFeedback(nil, for: nil)
        }
        liveRefresh.recordSignature(liveSignature())
    }

    /// Leaves the login item out: reading it is a round trip to another process, too slow to poll.
    private func liveSignature() -> String {
        let snapshot = snapshotProvider()
        return "\(snapshot)/\(displayProvider(snapshot))/\(voiceStatusProvider().signature)"
    }

    private var isShown: Bool {
        guard isViewLoaded else { return false }
        return view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor
    }

    /// Says each change once. A change made in System Settings waits until DevType is active, and a
    /// tab nobody is looking at stays silent.
    private func announceStatusChanges(in model: PermissionOverviewModel) {
        let changed = model.rows.filter { row in
            spokenStatuses[row.item].map { $0 != row.status } ?? false
        }
        let isFirstRender = spokenStatuses.isEmpty
        guard isFirstRender || !isShown || isAppActive() else { return }
        for row in model.rows { spokenStatuses[row.item] = row.status }
        guard isShown, !changed.isEmpty else { return }
        announce(changed.map(spokenStatus).joined(separator: ". "))
    }

    private func spokenStatus(_ row: PermissionOverviewModel.Row) -> String {
        "\(title(for: row.item)): \(statusText(row))"
    }

    // MARK: - Focus

    /// Every button that changes a permission or the login item, in reading order.
    private var actionButtons: [CapsuleButton] {
        func rowButtons(_ item: PermissionOverviewModel.Item) -> [CapsuleButton] { rowViews[item]?.buttons ?? [] }
        func buttons(in view: NSView) -> [CapsuleButton] {
            view.subviews.flatMap { ($0 as? CapsuleButton).map { [$0] } ?? buttons(in: $0) }
        }
        return rowButtons(.accessibility) + rowButtons(.inputMonitoring) + rowButtons(.postEvents)
            + buttons(in: voiceSection) + rowButtons(.openAtLogin)
    }

    private func focusedActionButton() -> CapsuleButton? {
        guard let focused = view.window?.firstResponder as? CapsuleButton else { return nil }
        return actionButtons.first { $0 === focused }
    }

    /// Granting a permission hides the button that was just used. Focus goes to the next thing to
    /// do on this tab; without one, the window's own repair takes over.
    private func moveFocus(from button: CapsuleButton) {
        guard let window = view.window, !KeyViewLoopCoordinator.isEligible(button) else { return }
        let buttons = actionButtons
        guard let index = buttons.firstIndex(where: { $0 === button }) else { return }
        let next = (buttons[index...] + buttons[..<index]).first { KeyViewLoopCoordinator.isEligible($0) }
        if let next { window.makeFirstResponder(next) }
    }

    private func render(_ row: PermissionOverviewModel.Row, isEmphasized: Bool) {
        guard let views = rowViews[row.item] else { return }
        let view = views.view
        view.setCopy(
            title: title(for: row.item),
            description: "\(requirementText(row.requirement)) · \(detail(for: row))"
        )
        view.setStatus(statusText(row), color: Self.color(row))
        for (button, action) in [(views.button, row.action), (views.secondaryButton, row.secondaryAction)] {
            button.isHidden = action == nil
            if let action { button.title = buttonTitle(action) }
        }
        views.button.style = isEmphasized && row.action?.isFirstStep == true ? .primary : .secondary
        view.buttonsDidChange()
    }

    private func summaryText(_ summary: PermissionOverviewModel.Summary) -> String {
        switch summary {
        case .ready:
            return loc.s("prefs.permissions.summary.ready")
        case .missing([.inputMonitoring]):
            // Accessibility alone still inserts snippets from the Command Palette and hotkeys.
            return loc.s("prefs.permissions.summary.triggersOff")
        case .missing(let kinds):
            let copy = PermissionCopy.localized(using: loc)
            let names = kinds.map { copy.settingsToggleDisplayName(for: $0) }.joined(separator: ", ")
            return loc.s("prefs.permissions.summary.missing", names)
        case .tapFailed:
            return loc.s("prefs.permissions.summary.tapFailed")
        case .insertionLimited:
            return loc.s("prefs.permissions.summary.limited")
        }
    }

    private func title(for item: PermissionOverviewModel.Item) -> String {
        switch item {
        case .accessibility: return loc.s("recovery.cap.accessibility")
        case .inputMonitoring: return loc.s("recovery.cap.inputMonitoring")
        case .postEvents: return loc.s("recovery.cap.postEvents")
        case .openAtLogin: return loc.s("menu.openAtLogin")
        }
    }

    private func detail(for row: PermissionOverviewModel.Row) -> String {
        if case .relaunch = row.action { return loc.s("prefs.permissions.relaunch.detail") }
        switch row.item {
        case .accessibility: return loc.s("prefs.permissions.accessibility.detail")
        case .inputMonitoring: return loc.s("prefs.permissions.inputMonitoring.detail")
        case .postEvents: return loc.s("prefs.permissions.postEvents.detail")
        case .openAtLogin:
            if row.status == .waitingForApproval { return loc.s("login.waiting.detail") }
            if row.status == .off, row.action == nil { return loc.s("login.install.detail") }
            return loc.s("prefs.permissions.openAtLogin.detail")
        }
    }

    private func requirementText(_ requirement: PermissionOverviewModel.Requirement) -> String {
        switch requirement {
        case .required: return loc.s("prefs.permissions.required")
        case .recommended: return loc.s("prefs.permissions.recommended")
        case .optional: return loc.s("prefs.permissions.optional")
        }
    }

    private func statusText(_ row: PermissionOverviewModel.Row) -> String {
        switch row.status {
        case .granted:
            return loc.s(row.item == .openAtLogin ? "login.state.on" : "recovery.status.granted")
        case .missing: return loc.s("recovery.status.missing")
        case .off: return loc.s("login.state.off")
        case .waitingForApproval: return loc.s("login.state.waiting")
        }
    }

    private static func color(_ row: PermissionOverviewModel.Row) -> NSColor {
        switch row.status {
        case .granted: return DevTypeTheme.statusGreen
        case .missing: return row.requirement == .required ? DevTypeTheme.accent : DevTypeTheme.statusOrange
        case .off: return DevTypeTheme.textSecondary
        case .waitingForApproval: return DevTypeTheme.statusOrange
        }
    }

    private func buttonTitle(_ action: PermissionOverviewModel.Action) -> String {
        switch action {
        case .request: return loc.s("recovery.request")
        case .openSettings(let kind):
            return PermissionCopy.localized(using: loc).openSettingsButtonTitle(for: kind)
        case .relaunch: return loc.s("recovery.relaunch")
        case .turnOnLoginItem: return loc.s("login.action.turnOn")
        case .openLoginItems: return loc.s("login.action.openSettings")
        }
    }

    // MARK: - Actions

    @objc private func rowActionTapped(_ sender: CapsuleButton) {
        guard let (item, views) = rowViews.first(where: { entry in entry.value.buttons.contains { $0 === sender } }),
              let row = model?.row(item),
              let action = sender === views.button ? row.action : row.secondaryAction else { return }
        switch action {
        case .request(let kind): request(kind)
        case .openSettings(let kind): openSettings(for: kind)
        case .relaunch(let kind): relaunch(for: kind)
        case .turnOnLoginItem: turnOnLoginItem()
        case .openLoginItems: loginItem.openSystemSettings()
        }
    }

    private func request(_ kind: PermissionKind) {
        requestHandler(kind)
        requested.insert(kind)
        refreshPermissions()
        onPermissionStateChanged?()
        // A grant is announced by the refresh above.
        guard let row = model?.rows.first(where: { $0.item.permissionKind == kind }),
              row.status == .missing else { return }
        // The system prompt may still be open; this says what to do once it is answered.
        let message = kind == .postEvent
            ? loc.s("prefs.permissions.requested.postEvents")
            : loc.s("prefs.permissions.requested.stillMissing", title(for: row.item))
        showFeedback(message, for: kind)
    }

    private func relaunch(for kind: PermissionKind) {
        DevTypeLog.app.info("[App] relaunch from permission preferences")
        // A failed spawn must not become an unrequested quit.
        if !relaunchHandler() { showFeedback(loc.s("recovery.relaunchFailed"), for: kind) }
    }

    @objc private func appDidBecomeActive() { noteReturnToApp() }

    /// A permission that is still denied after its System Settings pane was opened may have been
    /// turned on there: macOS can keep the grant from this process until it starts again. The
    /// coordinator's own recommendation comes too early for this, right after the first request.
    func noteReturnToApp() {
        guard isViewLoaded, !openedSettings.isEmpty else { return }
        refreshPermissions()
        let stillMissing = (model?.rows ?? []).filter { row in
            row.status == .missing && (row.item.permissionKind.map { openedSettings.contains($0) } ?? false)
        }
        openedSettings.removeAll()
        // Permission Recovery uses the same evidence when it decides whether to lead with Relaunch.
        let stillDenied = Set(stillMissing.compactMap(\.item.permissionKind))
        if !stillDenied.isEmpty { noteStillDeniedAfterSettings(stillDenied) }
        let new = stillMissing.filter { row in
            row.item.permissionKind.map { !awaitingRelaunch.contains($0) } ?? false
        }
        guard !new.isEmpty else { return }
        awaitingRelaunch.formUnion(new.compactMap(\.item.permissionKind))
        if let feedbackKind, awaitingRelaunch.contains(feedbackKind) { showFeedback(nil, for: nil) }
        refreshPermissions()
        guard isShown else { return }
        let names = new.map { title(for: $0.item) }.joined(separator: ", ")
        announce("\(names): \(loc.s("prefs.permissions.relaunch.detail"))")
    }

    private func openSettings(for kind: PermissionKind) {
        settingsOpener(kind) { [weak self] didOpen in
            guard let self else { return }
            guard !didOpen else {
                self.openedSettings.insert(kind)
                return
            }
            let message = PermissionCopy.localized(using: self.loc).settingsOpenFailureMessage(for: kind)
            // A voice row sits in another card, out of sight of this card's feedback line.
            if self.model?.rows.contains(where: { $0.item.permissionKind == kind }) == true {
                self.showFeedback(message, for: kind)
            } else {
                ToastPanel.show(message, symbol: "exclamationmark.triangle.fill", tone: .warning)
            }
        }
    }

    private func turnOnLoginItem() {
        do {
            _ = try loginItem.setEnabled(true)
            loginFeedbackLabel.isHidden = true
        } catch {
            let message = loc.s("alert.openAtLogin.message", error.localizedDescription)
            loginFeedbackLabel.stringValue = message
            loginFeedbackLabel.isHidden = false
            announce(message)
        }
        reload() // Also announces the new state.
    }

    private func showFeedback(_ message: String?, for kind: PermissionKind?) {
        feedbackKind = kind
        feedbackLabel.stringValue = message ?? ""
        feedbackLabel.isHidden = message == nil
        if let message { announce(message) }
    }

    @objc private func openRecoveryTapped() { openRecovery() }
    @objc private func openSetupTapped() { openSetup() }
    @objc private func openDiagnosticsTapped() { openDiagnostics() }

    // MARK: - Testing

    func buttonForTesting(_ item: PermissionOverviewModel.Item) -> CapsuleButton? { rowViews[item]?.button }
    func secondaryButtonForTesting(_ item: PermissionOverviewModel.Item) -> CapsuleButton? {
        rowViews[item]?.secondaryButton
    }

    func statusLabelForTesting(_ item: PermissionOverviewModel.Item) -> NSTextField? {
        rowViews[item]?.view.statusLabel
    }

    var summaryLabelForTesting: NSTextField { summaryLabel }
    var feedbackLabelForTesting: NSTextField { feedbackLabel }
    var loginFeedbackLabelForTesting: NSTextField { loginFeedbackLabel }
    func tickLiveRefreshForTesting() { liveRefresh.tick(requireVisible: false) }
}

private extension PermissionOverviewModel.Action {
    /// Asking inside DevType is the first step; System Settings is the fallback, and a relaunch is
    /// what is left once the switch there is on.
    var isFirstStep: Bool {
        switch self {
        case .request, .relaunch, .turnOnLoginItem: return true
        case .openSettings, .openLoginItems: return false
        }
    }
}
