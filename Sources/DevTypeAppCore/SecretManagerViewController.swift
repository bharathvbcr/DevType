import AppKit
import ExpanderEngine

/// A table that answers the keyboard.
///
/// Delete is handled here rather than as a button key equivalent on purpose: a key equivalent
/// fires wherever focus happens to be, so ⌫ would delete the selected secret while the user was
/// editing the search field. Bound to the table, it can only fire when the list has focus.
private final class SecretTableView: NSTableView {
    var onReturn: () -> Void = {}
    var onDelete: () -> Void = {}
    var onCopy: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        guard KeyboardNavigation.hasNoChordModifiers(event) else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 36, 76: onReturn() // Return, numpad Enter
        case 51, 117: onDelete() // Delete, forward delete
        default: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self && KeyboardNavigation.isCopyShortcut(event) {
            onCopy()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One secret, as two lines: what it is, and what it carries.
///
/// The value is never among the things it can render — `SecretModel` has no field holding one —
/// so the dots are a fixed mask rather than a redaction of something present.
private final class SecretRowView: NSView {
    private let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let maskLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary)
    private let detailLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary)
    private let disabledBadge = DevTypeTheme.makeLabel("", style: .tiny, weight: .semibold, color: DevTypeTheme.textTertiary)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        disabledBadge.wantsLayer = true
        disabledBadge.layer?.cornerRadius = 4
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.lineBreakMode = .byTruncatingTail

        let top = NSStackView(views: [titleLabel, disabledBadge])
        top.orientation = .horizontal
        top.alignment = .firstBaseline
        top.spacing = 6
        let bottom = NSStackView(views: [maskLabel, detailLabel])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 8
        let stack = NSStackView(views: [top, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `isMissingValue` replaces the mask: dots would promise a value this Mac does not have.
    func configure(_ secret: SecretModel, isMissingValue: Bool, loc: LocalizationManager) {
        titleLabel.stringValue = secret.displayTitle
        let missingText = isMissingValue ? loc.s("secrets.row.missingValue") : nil
        maskLabel.stringValue = missingText ?? "••••••••"
        maskLabel.textColor = isMissingValue ? DevTypeTheme.statusOrange : DevTypeTheme.textTertiary
        detailLabel.stringValue = secret.tags.joined(separator: " · ")
        detailLabel.isHidden = secret.tags.isEmpty
        disabledBadge.stringValue = secret.enabled ? "" : "  " + loc.s("manager.filter.disabled") + "  "
        disabledBadge.isHidden = secret.enabled
        titleLabel.textColor = secret.enabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        toolTip = secret.displayTitle
        // One spoken string per row: VoiceOver should not make the reader assemble four labels.
        dtSetAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(
            [secret.displayTitle,
             missingText,
             secret.tags.isEmpty ? nil : secret.tags.joined(separator: ", "),
             secret.enabled ? nil : loc.s("manager.filter.disabled")]
                .compactMap { $0 }.joined(separator: ", ")
        )
        dtHideSubviewsFromAccessibility()
    }
}

/// Interactive header pill button displaying the current biometric lock state and opening
/// `SecretProtectionPopoverController` on click.
final class SecretLockStatusButton: NSButton, ThemeReactive {
    private var tint: NSColor
    private var hovering = false { didSet { needsDisplay = true } }
    private var lastSnapshot: ThemeSnapshot

    init(text: String, tint: NSColor) {
        self.tint = tint
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        title = text
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityValue(text)
        setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .vertical)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(text: String, tint newTint: NSColor) {
        assertMainThread()
        title = text
        tint = newTint
        setAccessibilityValue(text)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    private func resolvedStatusSymbolName() -> String {
        if tint === DevTypeTheme.statusGreen { return "checkmark.circle.fill" }
        if tint === DevTypeTheme.statusOrange || tint === DevTypeTheme.accent || tint === DevTypeTheme.accentBright {
            return "exclamationmark.triangle.fill"
        }
        if tint === DevTypeTheme.statusBlue { return "lock.shield.fill" }
        return "circle.inset.filled"
    }

    private func resolvedLeadingGlyphWidth() -> CGFloat {
        guard lastSnapshot.differentiateWithoutColor else { return 6 }
        let symbolSize = lastSnapshot.scaled(10)
        if let glyph = DevTypeTheme.tintedSymbol(
            resolvedStatusSymbolName(),
            size: symbolSize,
            weight: .semibold,
            color: tint
        ) {
            return max(11, ceil(glyph.size.width))
        }
        return max(11, symbolSize)
    }

    private func resolvedChevronWidth() -> CGFloat {
        let symbolSize = lastSnapshot.scaled(9)
        if let chevron = DevTypeTheme.tintedSymbol(
            "chevron.down",
            size: symbolSize,
            weight: .semibold,
            color: tint
        ) {
            return max(symbolSize, ceil(chevron.size.width))
        }
        return symbolSize
    }

    override var intrinsicContentSize: NSSize {
        let font = lastSnapshot.font(for: .micro, weight: .semibold)
        let textSize = (title as NSString).size(withAttributes: [.font: font])
        let leadingWidth = resolvedLeadingGlyphWidth()
        let chevronWidth = resolvedChevronWidth()
        let width = 10 + leadingWidth + 6 + ceil(textSize.width) + 5 + chevronWidth + 9
        let height = max(lastSnapshot.scaled(24), ceil(textSize.height) + 8)
        return NSSize(width: ceil(width), height: ceil(height))
    }

    override func draw(_ dirtyRect: NSRect) {
        let highContrast = lastSnapshot.increaseContrast
        let borderWidth = lastSnapshot.borderWidth
        let inset = borderWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = max(0, rect.height / 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let highlighted = cell?.isHighlighted == true && isEnabled

        let fillAlpha: CGFloat = hovering
            ? (highContrast ? 0.28 : 0.22)
            : (highContrast ? 0.22 : 0.15)
        let strokeAlpha: CGFloat = hovering
            ? (highContrast ? 0.85 : 0.58)
            : (highContrast ? 0.72 : 0.40)

        tint.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        tint.withAlphaComponent(strokeAlpha).setStroke()
        path.lineWidth = borderWidth
        path.stroke()

        if highlighted {
            DevTypeTheme.pressedOverlay(0.14).setFill()
            path.fill()
        }

        DevTypeTheme.drawFocusRing(for: self, cornerRadius: radius)

        let font = lastSnapshot.font(for: .micro, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: tint
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        var x: CGFloat = 10

        if lastSnapshot.differentiateWithoutColor,
           let glyph = DevTypeTheme.tintedSymbol(
               resolvedStatusSymbolName(),
               size: lastSnapshot.scaled(10),
               weight: .semibold,
               color: tint
           ) {
            let glyphRect = NSRect(
                x: x,
                y: (bounds.height - glyph.size.height) / 2,
                width: glyph.size.width,
                height: glyph.size.height
            )
            glyph.draw(
                in: glyphRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += max(11, ceil(glyph.size.width)) + 6
        } else {
            let dotRect = NSRect(x: x, y: (bounds.height - 6) / 2, width: 6, height: 6)
            tint.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            x += 6 + 6
        }

        (title as NSString).draw(
            at: NSPoint(x: x, y: (bounds.height - textSize.height) / 2),
            withAttributes: attributes
        )
        x += textSize.width + 5

        if let chevron = DevTypeTheme.tintedSymbol(
            "chevron.down",
            size: lastSnapshot.scaled(9),
            weight: .semibold,
            color: tint
        ) {
            let chevronRect = NSRect(
                x: x,
                y: (bounds.height - chevron.size.height) / 2,
                width: chevron.size.width,
                height: chevron.size.height
            )
            chevron.draw(
                in: chevronRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 0.9,
                respectFlipped: true,
                hints: nil
            )
        }
    }
}

final class SecretManagerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    private let store: SnippetStore
    private let secretStore: SecretStore
    private let checklistStore: OnboardingChecklistStore
    private let biometricGate: BiometricGate
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let secretClipboard: SecretClipboard
    private let secretAccessCoordinator: SecretAccessCoordinator
    let vaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator
    let listErgonomics: ManagerListErgonomics
    /// The key-view loop coordinator owned by `focusManager`.
    var keyViewLoopCoordinator: KeyViewLoopCoordinator { focusManager.coordinator }
    private let vaultMonitor: VaultHealthMonitor
    private let vaultCoordinator: SecretVaultOperationCoordinator
    private let readinessCoordinator: OnboardingReadinessCoordinator
    private let clock: () -> Date
    private let onCopy: (SecretModel) -> Void
    private let onRepair: () -> Void
    private let onOpenPreferences: (() -> Void)?
    private let onBiometryPreferenceChanged: (() -> Void)?
    private let onClearClipboard: (() -> Void)?
    private let onOpenVaultRecovery: (() -> Void)?
    private let loc: LocalizationManager
    private let vaultBanner = VaultHealthBannerView()
    /// Below the key banner: the locked sync vault (above setup) or the backup reminder (last).
    private let noticeBanner = VaultHealthBannerView()
    private let search = DevTypeTheme.makeSearchField()
    private var searchFieldHandoff: SearchFieldTableHandoffDelegate?
    private let keyEpochBanner = GlassCardView(
        cornerRadius: DevTypeTheme.Radius.card,
        tint: DevTypeTheme.statusOrange.withAlphaComponent(0.12)
    )
    private let keyEpochBannerIcon = NSImageView()
    private let keyEpochBannerLabel = DevTypeTheme.makeLabel(
        "", style: .caption2, weight: .medium, color: DevTypeTheme.statusOrange, wrapping: true
    )
    private var bannerRestoreButton: CapsuleButton?
    private var bannerResetButton: CapsuleButton?
    private var lastKeyEpochHealth: SecretVaultHealth = .healthy
    private var lastVaultCondition: VaultCondition?
    private var lastKeychainLocked = false
    private let unlockKeychain: VaultRecoverySheet.KeychainUnlocker
    private let settingsOpener: SystemSettingsPaneOpener
    /// Background pushes for this library. `nil` for a store the app does not sync on its own.
    private let secretSyncCoordinator: SecretSyncCoordinator?
    private var secretSyncObserver: UUID?
    /// Enabled secrets listed here whose value this Mac does not have.
    private var missingValueIDs: Set<UUID> = []
    private var missingValueGeneration = 0
    private var backupPreferences: SecretBackupPreferences { SecretBackupPreferences(defaults: defaults) }
    private var backupStatus: BackupStatus = .notNeeded
    private let table = SecretTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let lockStatusButton = SecretLockStatusButton(text: "", tint: DevTypeTheme.statusGray)
    private let setupBanner = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.06))
    private let setupTitleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let protectionStepIcon = NSImageView()
    private let protectionStepLabel = AutoWrappingLabel()
    private let protectionStepStatusLabel = DevTypeTheme.makeLabel("", style: .caption2, weight: .medium, color: DevTypeTheme.textTertiary)
    private let enableProtectionButton = CapsuleButton(title: "", style: .primary, target: nil, action: nil)
    private let secretStepIcon = NSImageView()
    private let secretStepLabel = AutoWrappingLabel()
    private let secretStepStatusLabel = DevTypeTheme.makeLabel("", style: .caption2, weight: .medium, color: DevTypeTheme.textTertiary)
    private let bannerAddSecretButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)
    private let keyGuardBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let vaultSyncTitleLabel = AutoWrappingLabel()
    private let vaultSyncSubtitleLabel = AutoWrappingLabel()
    private let vaultSyncDetailsButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)
    private let vaultSyncSwitch = NSSwitch()
    private let librarySyncLabel = AutoWrappingLabel()
    private var vaultSyncButtonBar: AdaptiveButtonBar?
    private let librarySyncButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)
    private let backupStatusLabel = DevTypeTheme.makeLabel(
        "", style: .tiny, color: DevTypeTheme.textSecondary, wrapping: true
    )
    private let clearClipboardButton = CapsuleButton(title: "", symbol: "trash", style: .secondary, target: nil, action: nil)
    private var secrets: [SecretModel] = []
    private var listener: UUID?
    private var biometricObserver: UUID?
    private var clipboardObserver: UUID?
    private var preferencesObserver: NSObjectProtocol?
    private var readinessObserver: UUID?
    private var windowCloseObserver: NSObjectProtocol?
    private var isRefreshingSetupBanner = false
    private var vaultHealthObserver: UUID?
    private var vaultCoordinatorObserver: UUID?
    private var secretAccessResolvingObserver: UUID?
    private var countdownTimer: Timer?
    private var isViewVisible = false
    private var pendingHighlightSetup = false
    private var isCopyingSecret = false
    private var copyButtonHadFocusBeforeCopy = false
    private var hasCompletedInitialLoad = false
    /// Secrets this window deleted whose removal has not yet been seen by a reload. A reload
    /// clamps the selection only when it is the one that drops one of these rows, so a reload
    /// queued before the delete lands (store listener, search) cannot consume the clamp early.
    private var pendingDeletionClampIDs: Set<UUID> = []
    private var selectionButtons: [NSButton] = []
    private var actionButtons: [NSButton] = []
    private var vaultButtons: [NSButton] = []
    private var copyButton: CapsuleButton?
    private var exportVaultButton: CapsuleButton?
    private var restoreVaultButton: CapsuleButton?
    private var actionBarRowView: WrappingActionRowView?
    private let vaultOperationSpinner = NSProgressIndicator()
    private var repairButton: NSButton?
    let focusManager = WindowFocusManager()
    private let protectionPopoverPresenter = PopoverFocusPresenter()
    private var activeProtectionPopoverController: SecretProtectionPopoverController? {
        protectionPopoverPresenter.activeContentViewController as? SecretProtectionPopoverController
    }

    private let emptyState = EmptyStateView(symbol: "key.fill", ctaIdentifier: "secrets.empty.cta")

    var lockStatusTextForTesting: String { lockStatusButton.accessibilityValue() as? String ?? "" }
    var isCountdownTimerActiveForTesting: Bool { countdownTimer != nil }
    var isClearClipboardButtonVisibleForTesting: Bool { !clearClipboardButton.isHidden }
    var isSetupBannerVisibleForTesting: Bool { !setupBanner.isHidden }
    var isProtectionPopoverShownForTesting: Bool { protectionPopoverPresenter.isShown }
    var protectionPopoverControllerForTesting: SecretProtectionPopoverController? {
        activeProtectionPopoverController
    }

    var lockStatusButtonForTesting: NSButton { lockStatusButton }
    var enableProtectionButtonForTesting: NSButton { enableProtectionButton }
    var protectionStepTextForTesting: String { protectionStepLabel.stringValue }
    var protectionStepStatusForTesting: String {
        protectionStepStatusLabel.isHidden ? "" : protectionStepStatusLabel.stringValue
    }

    var bannerAddSecretButtonForTesting: NSButton { bannerAddSecretButton }
    var isVaultBannerVisibleForTesting: Bool { !vaultBanner.isHidden }
    var vaultBannerTextForTesting: String { vaultBanner.messageTextForTesting }
    var isKeyEpochBannerVisibleForTesting: Bool { !keyEpochBanner.isHidden }
    var keyEpochBannerTextForTesting: String { keyEpochBannerLabel.stringValue }
    var vaultSyncStatusTextForTesting: String { vaultSyncSubtitleLabel.stringValue }
    var isVaultSyncToggleOnForTesting: Bool { vaultSyncSwitch.state == .on }
    var isVaultSyncToggleEnabledForTesting: Bool { vaultSyncSwitch.isEnabled }
    var vaultSyncDetailsButtonForTesting: NSButton { vaultSyncDetailsButton }
    var vaultSyncSwitchForTesting: NSSwitch { vaultSyncSwitch }
    var vaultBannerActionButtonForTesting: NSButton? {
        vaultBanner.isHidden ? nil : vaultBanner.actionButtonForTesting
    }

    var noticeBannerForTesting: VaultHealthBannerView { noticeBanner }
    var missingValueIDsForTesting: Set<UUID> { missingValueIDs }
    var librarySyncTextForTesting: String { librarySyncLabel.stringValue }
    var librarySyncButtonForTesting: CapsuleButton { librarySyncButton }
    /// Every label beside the fixed-width controls of the sync card and the setup banner.
    var wrappingStatusLabelsForTesting: [NSTextField] {
        [vaultSyncTitleLabel, vaultSyncSubtitleLabel, librarySyncLabel, protectionStepLabel, secretStepLabel]
    }

    var backupStatusTextForTesting: String { backupStatusLabel.isHidden ? "" : backupStatusLabel.stringValue }
    var vaultCoordinatorForTesting: SecretVaultOperationCoordinator { vaultCoordinator }
    var isVaultOperationSpinnerActiveForTesting: Bool { !vaultOperationSpinner.isHidden }
    var vaultOperationSpinnerForTesting: NSProgressIndicator { vaultOperationSpinner }
    var exportVaultButtonForTesting: NSButton? { exportVaultButton }
    var restoreVaultButtonForTesting: NSButton? { restoreVaultButton }
    var copyButtonForTesting: NSButton? { copyButton }
    var selectionButtonsForTesting: [NSButton] { selectionButtons }
    var actionBarRowForTesting: WrappingActionRowView? { actionBarRowView }
    var keyGuardTextForTesting: String { keyGuardBadge.accessibilityValue() as? String ?? "" }
    var clearClipboardButtonForTesting: NSButton { clearClipboardButton }
    var tableViewForTesting: NSTableView { table }
    var focusManagerForTesting: WindowFocusManager { focusManager }
    var emptyStateViewForTesting: EmptyStateView { emptyState }
    var firstActionButtonForTesting: NSButton? { actionButtons.first }

    init(store: SnippetStore = .shared, secretStore: SecretStore? = nil,
         loc: LocalizationManager = .shared,
         checklistStore: OnboardingChecklistStore = .shared,
         biometricGate: BiometricGate = .shared,
         defaults: UserDefaults = .standard,
         notificationCenter: NotificationCenter = .default,
         secretClipboard: SecretClipboard = .shared,
         secretAccessCoordinator: SecretAccessCoordinator = .shared,
         vaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator? = nil,
         listErgonomics: ManagerListErgonomics? = nil,
         vaultMonitor: VaultHealthMonitor? = nil,
         vaultCoordinator: SecretVaultOperationCoordinator? = nil,
         unlockKeychain: @escaping VaultRecoverySheet.KeychainUnlocker = VaultRecoverySheet.unlockThroughAppDelegate,
         settingsOpener: SystemSettingsPaneOpener = .shared,
         secretSyncCoordinator: SecretSyncCoordinator? = nil,
         readinessCoordinator: OnboardingReadinessCoordinator? = nil,
         clock: @escaping () -> Date = Date.init,
         highlightSetup: Bool = false,
         onCopy: @escaping (SecretModel) -> Void, onRepair: @escaping () -> Void,
         onOpenPreferences: (() -> Void)? = nil,
         onBiometryPreferenceChanged: (() -> Void)? = nil,
         onClearClipboard: (() -> Void)? = nil,
         onOpenVaultRecovery: (() -> Void)? = nil) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        self.store = store
        self.secretStore = resolvedSecretStore
        self.loc = loc
        self.checklistStore = checklistStore
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.secretClipboard = secretClipboard
        self.secretAccessCoordinator = secretAccessCoordinator
        if let vaultAccessibilityCoordinator {
            self.vaultAccessibilityCoordinator = vaultAccessibilityCoordinator
            self.listErgonomics = listErgonomics ?? ManagerListErgonomics(
                announcementCoordinator: vaultAccessibilityCoordinator.announcementCoordinator
            )
        } else if let listErgonomics {
            self.listErgonomics = listErgonomics
            self.vaultAccessibilityCoordinator = SecretVaultAccessibilityCoordinator(
                gate: biometricGate,
                loc: loc,
                clock: clock,
                announcementCoordinator: listErgonomics.announcementCoordinator
            )
        } else {
            self.vaultAccessibilityCoordinator = .shared
            self.listErgonomics = ManagerListErgonomics(
                announcementCoordinator: SecretVaultAccessibilityCoordinator.shared.announcementCoordinator
            )
        }
        // The banner must describe the vault this manager edits. A manager over another secret
        // store (a scratch library, a test) gets its own monitor instead of inheriting the
        // process-wide one, whose condition reflects the shared vault and would otherwise take
        // the single banner slot from this store's setup and key-epoch banners.
        let resolvedVaultMonitor = vaultMonitor ?? (resolvedSecretStore === SecretStore.shared
            ? .shared
            : VaultHealthMonitor(store: resolvedSecretStore))
        self.vaultMonitor = resolvedVaultMonitor
        self.vaultCoordinator = vaultCoordinator ?? SecretVaultOperationCoordinator(
            store: store,
            secretStore: resolvedSecretStore,
            biometricGate: biometricGate,
            defaults: defaults,
            vaultMonitor: resolvedVaultMonitor,
            loc: loc,
            accessibilityCoordinator: self.vaultAccessibilityCoordinator
        )
        let resolvedReadinessCoordinator = readinessCoordinator ?? OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: store,
            biometricGate: biometricGate,
            notificationCenter: notificationCenter,
            requireBiometryProvider: { availability in
                SecretPreferences.requireBiometry(defaults: defaults, availability: availability)
            },
            secretCountProvider: {
                store.loadSecrets().count
            }
        )
        self.readinessCoordinator = resolvedReadinessCoordinator
        self.unlockKeychain = unlockKeychain
        self.settingsOpener = settingsOpener
        self.secretSyncCoordinator = secretSyncCoordinator ?? (store === SnippetStore.shared ? .shared : nil)
        self.clock = clock
        self.pendingHighlightSetup = highlightSetup
        self.onCopy = onCopy
        self.onRepair = onRepair
        self.onOpenPreferences = onOpenPreferences
        self.onBiometryPreferenceChanged = onBiometryPreferenceChanged
        self.onClearClipboard = onClearClipboard
        self.onOpenVaultRecovery = onOpenVaultRecovery
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = ThemedSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 620, height: 470),
            background: { DevTypeTheme.windowBackground }
        )
        root.onPerformKeyEquivalent = { [weak self] event in
            guard let self else { return false }
            return KeyboardNavigation.handleSearchShortcut(event, searchField: self.search)
        }
        root.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.attachFocusManager(to: window)
            } else {
                self.focusManager.detach()
            }
        }
        view = root

        let badge = IconBadgeView(symbol: "key.fill", tint: DevTypeTheme.accent, size: 34, pointSize: 15)
        let title = DevTypeTheme.makeLabel(loc.s("secrets.title"),
                                           style: .largeTitle, weight: .semibold, color: DevTypeTheme.textPrimary)
        let hint = DevTypeTheme.makeLabel(loc.s("secrets.hint"),
                                          style: .caption2, color: DevTypeTheme.textTertiary, wrapping: true)
        // The stack's low resistance alone does not let a wrapping label narrow: the label keeps
        // its default resistance and holds the header at its single-line width, which at large
        // text scale pushes the whole window content past its minimum width.
        hint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let headingText = NSStackView(views: [title, hint])
        headingText.orientation = .vertical
        headingText.alignment = .leading
        headingText.spacing = 2
        headingText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headingText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        lockStatusButton.identifier = .init("secrets.lockStatus")
        lockStatusButton.setAccessibilityLabel(loc.s("secrets.lockStatus.axLabel"))
        lockStatusButton.target = self
        lockStatusButton.action = #selector(lockStatusTapped)

        let header = NSStackView(views: [badge, headingText, lockStatusButton])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        buildSetupBanner()
        let vaultSyncBar = makeVaultSyncBar()

        search.placeholderString = loc.s("menu.searchSecrets.placeholder")
        search.target = self
        search.action = #selector(reload)
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel(loc.s("menu.searchSecrets.placeholder"))

        keyEpochBanner.identifier = .init("secrets.keyEpochBanner")
        keyEpochBanner.translatesAutoresizingMaskIntoConstraints = false
        keyEpochBanner.isHidden = true

        if let shield = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            keyEpochBannerIcon.image = shield.withSymbolConfiguration(config)
        }
        keyEpochBannerIcon.contentTintColor = DevTypeTheme.statusOrange
        keyEpochBannerIcon.translatesAutoresizingMaskIntoConstraints = false
        keyEpochBannerIcon.dtSetAccessibilityElement(false)
        keyEpochBannerIcon.setContentHuggingPriority(.required, for: .horizontal)
        keyEpochBannerIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        keyEpochBannerLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        keyEpochBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bannerRestore = CapsuleButton(
            title: loc.s("secrets.vault.restore"),
            style: .secondary,
            target: self,
            action: #selector(restoreVaultTapped)
        )
        bannerRestore.identifier = .init("secrets.banner.restoreVault")
        bannerRestore.dtBindFont(style: .caption2, weight: .medium)
        bannerRestoreButton = bannerRestore

        let bannerReset = CapsuleButton(
            title: loc.s("secrets.vault.reset"),
            style: .destructive,
            target: self,
            action: #selector(resetVaultTapped)
        )
        bannerReset.identifier = .init("secrets.banner.resetVault")
        bannerReset.dtBindFont(style: .caption2, weight: .medium)
        bannerResetButton = bannerReset

        let bannerActions = NSStackView(views: [bannerRestore, bannerReset])
        bannerActions.orientation = .horizontal
        bannerActions.alignment = .centerY
        bannerActions.spacing = 6
        bannerActions.setContentHuggingPriority(.required, for: .horizontal)

        let bannerRow = NSStackView(views: [keyEpochBannerIcon, keyEpochBannerLabel, bannerActions])
        bannerRow.orientation = .horizontal
        bannerRow.alignment = .centerY
        bannerRow.spacing = 10
        bannerRow.translatesAutoresizingMaskIntoConstraints = false
        keyEpochBanner.contentView.addSubview(bannerRow)
        NSLayoutConstraint.activate([
            bannerRow.leadingAnchor.constraint(equalTo: keyEpochBanner.contentView.leadingAnchor, constant: 12),
            bannerRow.trailingAnchor.constraint(equalTo: keyEpochBanner.contentView.trailingAnchor, constant: -12),
            bannerRow.topAnchor.constraint(equalTo: keyEpochBanner.contentView.topAnchor, constant: 10),
            bannerRow.bottomAnchor.constraint(equalTo: keyEpochBanner.contentView.bottomAnchor, constant: -10)
        ])

        let column = NSTableColumn(identifier: .init("secret"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dtBindRowHeight(base: 44)
        table.style = .inset
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(editSecret)
        table.onReturn = { [weak self] in self?.copySecret() }
        table.onDelete = { [weak self] in self?.deleteSecret() }
        table.onCopy = { [weak self] in self?.copySecret() }
        table.setAccessibilityLabel(loc.s("secrets.title"))

        let handoff = SearchFieldTableHandoffDelegate(
            searchField: search,
            tableView: table,
            onClearSearch: { [weak self] in self?.reload() }
        )
        searchFieldHandoff = handoff
        search.delegate = handoff

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        card.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(scroll)

        emptyState.isHidden = true
        card.contentView.addSubview(emptyState)

        status.dtBindFont(style: .caption2)
        status.textColor = .systemOrange

        let keyboardHint = DevTypeTheme.makeLabel(loc.s("secrets.keyboard.hint"),
                                                  style: .tiny, color: DevTypeTheme.textTertiary)

        // Symbols match the snippet manager's action bar: the two windows are siblings and should
        // not read as two different apps.
        actionButtons = []
        for (key, symbol, action, style) in [
            ("secrets.add", "plus", #selector(addSecret), CapsuleButton.Style.primary),
            ("secrets.edit", "pencil", #selector(editSecret), .secondary),
            ("menu.copySecret", "doc.on.doc", #selector(copySecret), .secondary),
            ("secrets.delete", "trash", #selector(deleteSecret), .destructive)
        ] {
            let button = CapsuleButton(title: loc.s(key), symbol: symbol, style: style, target: self, action: action)
            actionButtons.append(button)
            if key != "secrets.add" { selectionButtons.append(button) }
            if key == "menu.copySecret" { copyButton = button }
            // Modifier-based only. An unmodified key equivalent fires from the search field too.
            if key == "secrets.add" { button.keyEquivalent = "n"; button.keyEquivalentModifierMask = .command }
            if key == "secrets.edit" { button.keyEquivalent = "e"; button.keyEquivalentModifierMask = .command }
        }

        let exportBtn = CapsuleButton(
            title: loc.s("secrets.vault.export"),
            symbol: "lock",
            style: .secondary,
            target: self,
            action: #selector(exportVaultTapped)
        )
        exportBtn.identifier = .init("secrets.exportVault")
        exportVaultButton = exportBtn

        let restoreBtn = CapsuleButton(
            title: loc.s("secrets.vault.restore"),
            symbol: "archivebox",
            style: .secondary,
            target: self,
            action: #selector(restoreVaultTapped)
        )
        restoreBtn.identifier = .init("secrets.restoreVault")
        restoreVaultButton = restoreBtn

        vaultOperationSpinner.style = .spinning
        vaultOperationSpinner.controlSize = .small
        vaultOperationSpinner.isDisplayedWhenStopped = false
        vaultOperationSpinner.translatesAutoresizingMaskIntoConstraints = false
        vaultOperationSpinner.isHidden = true
        vaultOperationSpinner.setAccessibilityLabel(
            SecretVaultOperationCoordinator.State.idle.accessibilityStatus.spinnerLabel(loc: loc)
        )

        vaultButtons = [exportBtn, restoreBtn]

        keyGuardBadge.identifier = .init("secrets.keyGuard")
        keyGuardBadge.setAccessibilityRole(.staticText)
        keyGuardBadge.setAccessibilityLabel(loc.s("secrets.keyGuard.axLabel"))

        let buttons = WrappingActionRowView(
            arrangedSubviews: actionButtons + [vaultOperationSpinner, exportBtn, restoreBtn, keyGuardBadge],
            horizontalSpacing: 6,
            verticalSpacing: 8,
            fallbackWidth: 692
        )
        buttons.identifier = .init("secrets.actionBar")
        actionBarRowView = buttons

        clearClipboardButton.title = loc.s("secrets.clearClipboard")
        clearClipboardButton.identifier = .init("secrets.clearClipboard")
        clearClipboardButton.target = self
        clearClipboardButton.action = #selector(clearClipboardTapped)
        clearClipboardButton.isHidden = !secretClipboard.hasOutstandingSecret

        let repair = CapsuleButton(title: loc.s("secrets.repair"), target: self, action: #selector(repairStorage))
        repair.toolTip = loc.s("secrets.repair.hint")
        repair.dtBindFont(style: .caption2, weight: .medium)
        repairButton = repair

        backupStatusLabel.identifier = .init("secrets.backupStatus")
        // Wraps beside the Repair button rather than taking a row of its own from the list.
        backupStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        backupStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footer = NSStackView(views: [backupStatusLabel, keyboardHint, repair])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12

        // One banner slot above the search field, highest priority first: vault health /
        // recovery (#243), key-epoch warning (#248), locked sync vault, setup (#204), backup
        // reminder. At most one is visible.
        noticeBanner.identifier = .init("secrets.noticeBanner")
        let stack = NSStackView(views: [header, vaultSyncBar, vaultBanner, keyEpochBanner, noticeBanner, setupBanner, search, card, status, clearClipboardButton, buttons, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(12, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            setupBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            vaultBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            noticeBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            keyEpochBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            vaultSyncBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 152),
            scroll.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -4),
            emptyState.centerXAnchor.constraint(equalTo: card.contentView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: card.contentView.centerYAnchor),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: card.contentView.leadingAnchor, constant: 24),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: card.contentView.trailingAnchor, constant: -24)
        ])

        rebuildKeyViewLoop()
    }

    private func makeVaultSyncBar() -> NSView {
        let syncCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.06))
        syncCard.translatesAutoresizingMaskIntoConstraints = false
        syncCard.identifier = .init("secrets.vaultSync.bar")

        let icon = IconBadgeView(symbol: "icloud.and.arrow.up", tint: DevTypeTheme.accent, size: 24, pointSize: 11)
        vaultSyncTitleLabel.stringValue = loc.s("secrets.vaultSync.title")
        librarySyncLabel.identifier = .init("secrets.vaultSync.library")
        vaultSyncTitleLabel.dtBindFont(style: .callout, weight: .semibold)
        vaultSyncTitleLabel.textColor = DevTypeTheme.textPrimary
        for label in [vaultSyncSubtitleLabel, librarySyncLabel] {
            label.dtBindFont(style: .micro)
            label.textColor = DevTypeTheme.textSecondary
        }

        let textStack = NSStackView(views: [vaultSyncTitleLabel, vaultSyncSubtitleLabel, librarySyncLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.fillWidth()
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        vaultSyncDetailsButton.title = loc.s("secrets.vaultSync.details")
        vaultSyncDetailsButton.identifier = .init("secrets.vaultSync.details")
        vaultSyncDetailsButton.dtBindFont(style: .caption2, weight: .medium)
        vaultSyncDetailsButton.target = self
        vaultSyncDetailsButton.action = #selector(showVaultSyncDetails)

        vaultSyncSwitch.controlSize = .small
        vaultSyncSwitch.identifier = .init("secrets.vaultSync.toggle")
        vaultSyncSwitch.target = self
        vaultSyncSwitch.action = #selector(vaultSyncToggled)
        vaultSyncSwitch.setAccessibilityLabel(loc.s("secrets.vaultSync.title"))
        vaultSyncSwitch.setContentHuggingPriority(.required, for: .horizontal)
        vaultSyncSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Sharing the key does not move secrets, so the control that does sits beside it.
        librarySyncButton.title = loc.s("secrets.vaultSync.library.open")
        librarySyncButton.identifier = .init("secrets.vaultSync.library.open")
        librarySyncButton.dtBindFont(style: .caption2, weight: .medium)
        librarySyncButton.target = self
        librarySyncButton.action = #selector(librarySyncTapped)

        let row = NSStackView(views: [icon, textStack, vaultSyncSwitch])
        row.orientation = .horizontal
        row.alignment = .top
        row.distribution = .fill
        row.spacing = 10

        // The buttons sit under the text. Beside it they left the status too little room to read.
        let buttonBar = AdaptiveButtonBar(buttons: [vaultSyncDetailsButton, librarySyncButton])
        vaultSyncButtonBar = buttonBar
        let content = NSStackView(views: [row, buttonBar])
        content.orientation = .vertical
        content.spacing = 8
        content.fillWidth()
        content.translatesAutoresizingMaskIntoConstraints = false
        syncCard.contentView.addSubview(content)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: syncCard.contentView.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: syncCard.contentView.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: syncCard.contentView.topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: syncCard.contentView.bottomAnchor, constant: -8)
        ])
        return syncCard
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        listener = store.addGroupListener { [weak self] _ in
            DispatchQueue.main.async { self?.reload() }
        }
        biometricObserver = biometricGate.addStateObserver { [weak self] state in
            self?.refreshLockStatus(state: state)
        }
        clipboardObserver = secretClipboard.addObserver { [weak self] _ in
            self?.refreshClipboardAction()
        }
        preferencesObserver = notificationCenter.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let readiness = self.readinessCoordinator.refresh()
            self.refreshLockStatus()
            self.refreshSetupBanner(snapshot: readiness)
            self.activeProtectionPopoverController?.refreshState()
        }
        readinessObserver = readinessCoordinator.addObserver { [weak self] snapshot in
            self?.refreshSetupBanner(snapshot: snapshot)
        }
        vaultHealthObserver = vaultMonitor.addObserver { [weak self] condition in
            self?.applyVaultHealthBanner(condition)
        }
        vaultCoordinator.onBiometryUpdated = { [weak self] _ in
            self?.handleBiometryPreferenceUpdated()
        }
        vaultCoordinator.onReload = { [weak self] in
            self?.reload()
        }
        vaultCoordinator.onRefreshVaultHealthBanner = { [weak self] in
            self?.refreshVaultHealthBanner()
        }
        vaultCoordinator.onRefreshSyncStatus = { [weak self] in
            self?.refreshAfterSync()
        }
        vaultCoordinator.onRefreshBackupStatus = { [weak self] in
            self?.refreshBackupStatus()
        }
        vaultCoordinatorObserver = vaultCoordinator.addStateObserver { [weak self] state in
            self?.applyVaultOperationState(state)
        }
        secretAccessResolvingObserver = secretAccessCoordinator.addResolvingObserver { [weak self] resolving in
            self?.applyCopyResolvingState(resolving)
        }
        reload()
        hasCompletedInitialLoad = true
        secretSyncObserver = secretSyncCoordinator?.addStateObserver { [weak self] state in
            guard state != .syncing else { return }
            self?.refreshAfterSync()
        }
        refreshLockStatus()
        refreshClipboardAction()
        refreshVaultHealthBanner()
        refreshVaultSyncStatus()
        if secretAccessCoordinator.isResolving {
            applyCopyResolvingState(true)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        isViewVisible = true
        installWindowCloseObserver()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        let readiness = readinessCoordinator.refresh()
        refreshLockStatus()
        refreshSetupBanner(snapshot: readiness)
        refreshClipboardAction()
        refreshVaultHealthBanner()
        refreshVaultSyncStatus()
        let preferSetupAction = pendingHighlightSetup
        pendingHighlightSetup = false
        applyInitialFocus(for: readiness.vault, preferSetupAction: preferSetupAction)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        isViewVisible = false
        closeProtectionPopover(handoffToAnotherWindow: true)
        removeWindowCloseObserver()
        stopCountdownTimer()
    }

    deinit {
        focusManager.detach()
        countdownTimer?.invalidate()
        protectionPopoverPresenter.close(handoffToAnotherWindow: true)
        listErgonomics.resetAnnouncements()
        if let listener { store.removeListener(token: listener) }
        if let biometricObserver { biometricGate.removeStateObserver(biometricObserver) }
        if let clipboardObserver { secretClipboard.removeObserver(clipboardObserver) }
        if let preferencesObserver { notificationCenter.removeObserver(preferencesObserver) }
        if let readinessObserver { readinessCoordinator.removeObserver(readinessObserver) }
        if let windowCloseObserver { notificationCenter.removeObserver(windowCloseObserver) }
        if let vaultHealthObserver { vaultMonitor.removeObserver(vaultHealthObserver) }
        if let vaultCoordinatorObserver { vaultCoordinator.removeStateObserver(vaultCoordinatorObserver) }
        if let secretSyncObserver { secretSyncCoordinator?.removeStateObserver(secretSyncObserver) }
        if let secretAccessResolvingObserver {
            secretAccessCoordinator.removeResolvingObserver(secretAccessResolvingObserver)
        }
    }

    func setHighlightSetup(_ highlight: Bool) {
        let readiness = readinessCoordinator.refresh()
        if isViewLoaded {
            refreshSetupBanner(snapshot: readiness)
        }
        guard highlight else {
            pendingHighlightSetup = false
            return
        }
        guard isViewVisible, let window = view.window else {
            pendingHighlightSetup = true
            return
        }
        pendingHighlightSetup = false
        guard window.attachedSheet == nil,
              let setupButton = activeSetupActionButton(for: readiness.vault) else {
            return
        }
        window.makeFirstResponder(setupButton)
    }

    private func buildSetupBanner() {
        setupBanner.identifier = .init("secrets.setupBanner")
        setupBanner.translatesAutoresizingMaskIntoConstraints = false

        setupTitleLabel.stringValue = loc.s("secrets.setup.title")
        setupTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        protectionStepIcon.translatesAutoresizingMaskIntoConstraints = false
        protectionStepIcon.imageScaling = .scaleProportionallyDown
        protectionStepIcon.dtSetAccessibilityElement(false)
        protectionStepLabel.dtBindFont(style: .caption)
        protectionStepLabel.textColor = DevTypeTheme.textPrimary

        enableProtectionButton.identifier = .init("secrets.setup.enableProtection")
        enableProtectionButton.dtBindFont(style: .caption2, weight: .semibold)
        enableProtectionButton.target = self
        enableProtectionButton.action = #selector(enableProtectionFromBanner)

        let protectionRow = NSStackView(views: [
            protectionStepIcon,
            protectionStepLabel,
            protectionStepStatusLabel,
            enableProtectionButton
        ])
        protectionRow.orientation = .horizontal
        protectionRow.alignment = .firstBaseline
        protectionRow.distribution = .fill
        protectionRow.spacing = 8
        protectionRow.translatesAutoresizingMaskIntoConstraints = false

        secretStepIcon.translatesAutoresizingMaskIntoConstraints = false
        secretStepIcon.imageScaling = .scaleProportionallyDown
        secretStepIcon.dtSetAccessibilityElement(false)
        secretStepLabel.stringValue = loc.s("secrets.setup.step.addSecret")
        secretStepLabel.dtBindFont(style: .caption)
        secretStepLabel.textColor = DevTypeTheme.textPrimary

        bannerAddSecretButton.title = loc.s("secrets.add")
        bannerAddSecretButton.identifier = .init("secrets.setup.addSecret")
        bannerAddSecretButton.dtBindFont(style: .caption2, weight: .medium)
        bannerAddSecretButton.target = self
        bannerAddSecretButton.action = #selector(addSecret)

        let secretRow = NSStackView(views: [
            secretStepIcon,
            secretStepLabel,
            secretStepStatusLabel,
            bannerAddSecretButton
        ])
        secretRow.orientation = .horizontal
        secretRow.alignment = .firstBaseline
        secretRow.distribution = .fill
        secretRow.spacing = 8
        secretRow.translatesAutoresizingMaskIntoConstraints = false

        let fixedWidthViews: [NSView] = [
            protectionStepStatusLabel, secretStepStatusLabel, enableProtectionButton, bannerAddSecretButton
        ]
        for fixed in fixedWidthViews {
            fixed.setContentHuggingPriority(.required, for: .horizontal)
            fixed.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let bannerStack = NSStackView(views: [setupTitleLabel, protectionRow, secretRow])
        bannerStack.orientation = .vertical
        bannerStack.alignment = .leading
        bannerStack.spacing = 6
        bannerStack.translatesAutoresizingMaskIntoConstraints = false

        setupBanner.contentView.addSubview(bannerStack)
        NSLayoutConstraint.activate([
            protectionStepIcon.widthAnchor.constraint(equalToConstant: 16),
            protectionStepIcon.heightAnchor.constraint(equalToConstant: 16),
            secretStepIcon.widthAnchor.constraint(equalToConstant: 16),
            secretStepIcon.heightAnchor.constraint(equalToConstant: 16),
            bannerStack.topAnchor.constraint(equalTo: setupBanner.contentView.topAnchor, constant: 10),
            bannerStack.leadingAnchor.constraint(equalTo: setupBanner.contentView.leadingAnchor, constant: 14),
            bannerStack.trailingAnchor.constraint(equalTo: setupBanner.contentView.trailingAnchor, constant: -14),
            bannerStack.bottomAnchor.constraint(equalTo: setupBanner.contentView.bottomAnchor, constant: -10),
            protectionRow.widthAnchor.constraint(equalTo: bannerStack.widthAnchor),
            secretRow.widthAnchor.constraint(equalTo: bannerStack.widthAnchor)
        ])
    }

    private func installWindowCloseObserver() {
        removeWindowCloseObserver()
        guard let window = view.window else { return }
        windowCloseObserver = notificationCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.closeProtectionPopover()
        }
    }

    private func removeWindowCloseObserver() {
        if let windowCloseObserver {
            notificationCenter.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
    }

    func refreshSetupBanner(
        hasSecrets overrideHasSecrets: Bool? = nil,
        snapshot overrideSnapshot: OnboardingReadinessSnapshot? = nil
    ) {
        guard !isRefreshingSetupBanner else { return }
        isRefreshingSetupBanner = true
        defer { isRefreshingSetupBanner = false }

        let readiness: OnboardingReadinessSnapshot
        if let overrideSnapshot {
            readiness = overrideSnapshot
        } else if let overrideHasSecrets {
            readiness = readinessCoordinator.refresh(
                reconcileVault: false,
                secretCountOverride: overrideHasSecrets ? 1 : 0
            )
        } else {
            readiness = readinessCoordinator.snapshot
        }

        let vault = readiness.vault

        // One banner slot above the search field: vault health / recovery outranks setup.
        let slotIsFree = vaultBanner.isHidden && keyEpochBanner.isHidden
        let syncVaultLocked = slotIsFree && !missingValueIDs.isEmpty
            && SecretSyncVault.isLocked(in: store.activePackageURL)
        let shouldShow = vault.shouldShowSetupBanner && slotIsFree && !syncVaultLocked
        setupBanner.isHidden = !shouldShow
        if syncVaultLocked {
            showSyncVaultLockedBanner()
        } else if slotIsFree, !shouldShow, backupPreferences.shouldShowNudge(for: backupStatus) {
            showBackupReminder()
        } else {
            noticeBanner.hide()
        }
        guard shouldShow else {
            enableProtectionButton.isHidden = true
            enableProtectionButton.nextKeyView = nil
            bannerAddSecretButton.isHidden = true
            bannerAddSecretButton.nextKeyView = nil
            rebuildKeyViewLoop()
            return
        }

        let availability = vault.availability
        // With no login password this step is recommended, never required: it is not done, and it
        // does not hold up adding a secret.
        let needsLoginPassword = !availability.canGate
        let protectionDone = vault.isProtectionSatisfied && !needsLoginPassword
        let hasSecrets = vault.hasSecrets

        protectionStepIcon.image = DevTypeTheme.tintedSymbol(
            protectionDone ? "checkmark.circle.fill" : "circle",
            size: 14,
            weight: .semibold,
            color: protectionDone ? DevTypeTheme.statusGreen : DevTypeTheme.textTertiary
        )
        enableProtectionButton.style = .primary
        switch availability {
        case .biometry(let name):
            protectionStepLabel.stringValue = loc.s("secrets.setup.step.biometry", name)
            enableProtectionButton.title = loc.s("secrets.setup.action.turnOnBiometry", name)
        case .passwordOnly:
            protectionStepLabel.stringValue = loc.s("secrets.setup.step.password")
            enableProtectionButton.title = loc.s("secrets.setup.action.turnOn")
        case .unavailable:
            protectionStepLabel.stringValue = loc.s("secrets.setup.step.unavailable")
            enableProtectionButton.title = loc.s("secret.setupHint.openSettings")
            enableProtectionButton.style = .secondary
        }
        protectionStepLabel.textColor = protectionDone ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary
        enableProtectionButton.isHidden = protectionDone
        if protectionDone {
            enableProtectionButton.nextKeyView = nil
        }
        protectionStepStatusLabel.isHidden = !protectionDone && !needsLoginPassword
        protectionStepStatusLabel.stringValue = needsLoginPassword
            ? loc.s("secrets.setup.recommended")
            : loc.s("secrets.setup.done")

        secretStepIcon.image = DevTypeTheme.tintedSymbol(
            hasSecrets ? "checkmark.circle.fill" : "circle",
            size: 14,
            weight: .semibold,
            color: hasSecrets ? DevTypeTheme.statusGreen : DevTypeTheme.textTertiary
        )
        secretStepLabel.textColor = hasSecrets ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary
        bannerAddSecretButton.style = vault.isProtectionSatisfied ? .primary : .secondary
        bannerAddSecretButton.isHidden = hasSecrets
        if hasSecrets {
            bannerAddSecretButton.nextKeyView = nil
        }
        secretStepStatusLabel.isHidden = !hasSecrets
        secretStepStatusLabel.stringValue = loc.s("secrets.setup.done")

        rebuildKeyViewLoop()
    }

    private func showSyncVaultLockedBanner() {
        noticeBanner.show(
            VaultHealthBannerView.Content(
                message: loc.s("secrets.syncVault.locked.banner"),
                actionTitle: loc.s("secrets.syncVault.unlockButton"),
                actionSymbol: "lock.open",
                symbol: "lock.fill",
                tint: DevTypeTheme.statusOrange
            ),
            onAction: { [weak self] in self?.unlockSyncVaultTapped() }
        )
    }

    private func showBackupReminder() {
        noticeBanner.show(
            VaultHealthBannerView.Content(
                message: loc.s("secrets.backup.nudge.message"),
                actionTitle: loc.s("secrets.vault.export"),
                actionSymbol: "lock",
                symbol: "externaldrive.badge.checkmark",
                tint: DevTypeTheme.accent,
                dismissTitle: loc.s("secrets.backup.nudge.notNow")
            ),
            onAction: { [weak self] in self?.exportVaultTapped() },
            onDismiss: { [weak self] in
                guard let self else { return }
                self.backupPreferences.dismissNudge()
                self.vaultAccessibilityCoordinator.restoreFocus(
                    to: [self.table, self.search],
                    whenHiding: self.noticeBanner.dismissButtonForTesting
                )
                self.refreshSetupBanner()
            }
        )
    }

    private func unlockSyncVaultTapped() {
        guard let packageURL = store.activePackageURL else { return }
        // Asking for the passphrase is gated, and this Mac has nothing to gate with.
        guard biometricGate.availability().canGate else {
            SecretSetupRefusal.present(
                title: loc.s("secrets.syncVault.unlockButton"),
                reason: loc.s("secrets.syncVault.authUnavailable"),
                gate: biometricGate,
                window: view.window,
                loc: loc,
                settingsOpener: settingsOpener
            )
            return
        }
        vaultCoordinator.beginSyncEnableOrUnlock(in: packageURL, from: view.window) { [weak self] in
            self?.reload()
        }
    }

    /// Finds listed secrets with no value here. Existence only, off the main thread, because a
    /// Keychain or archive wait must not hold up the list.
    private func refreshMissingValues(for all: [SecretModel]) {
        missingValueGeneration += 1
        let generation = missingValueGeneration
        let ids = all.filter(\.enabled).map(\.id)
        guard !ids.isEmpty else {
            applyMissingValues([])
            return
        }
        let values = secretStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A locked keychain or an unusable key fails every lookup. That is not "no value".
            let canJudge = !values.isKeychainLocked() && !values.vaultHealth().needsRecovery
            let missing: Set<UUID> = canJudge ? Set(ids.filter { !values.hasSecret(for: $0) }) : []
            DispatchQueue.main.async {
                guard let self, generation == self.missingValueGeneration else { return }
                self.applyMissingValues(missing)
            }
        }
    }

    private func applyMissingValues(_ missing: Set<UUID>) {
        let changed = missing.symmetricDifference(missingValueIDs)
        guard !changed.isEmpty else { return }
        missingValueIDs = missing
        let rows = IndexSet(secrets.indices.filter { changed.contains(secrets[$0].id) })
        if !rows.isEmpty {
            table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        }
        refreshSetupBanner()
    }

    /// A sync started anywhere (Preferences, another window, a background push) can bring values
    /// without changing the library, so no store listener would refresh this window.
    private func refreshAfterSync() {
        let all = store.loadSecrets()
        refreshVaultSyncStatus()
        refreshBackupStatus(for: all)
        refreshMissingValues(for: all)
    }

    private func refreshBackupStatus(for all: [SecretModel]? = nil) {
        backupStatus = BackupStatus.evaluate(
            secrets: all ?? store.loadSecrets(),
            in: store,
            preferences: backupPreferences
        )
        let text = backupStatus.statusText(loc: loc)
        backupStatusLabel.stringValue = text ?? ""
        backupStatusLabel.isHidden = text == nil
        backupStatusLabel.textColor = backupStatus.needsAttention
            ? DevTypeTheme.statusOrange
            : DevTypeTheme.textSecondary
        refreshSetupBanner()
    }

    private func activeSetupActionButton(
        for vault: OnboardingReadinessSnapshot.VaultReadiness
    ) -> NSButton? {
        guard !setupBanner.isHidden else { return nil }
        if !vault.isProtectionSatisfied {
            guard !enableProtectionButton.isHidden, enableProtectionButton.isEnabled else {
                return nil
            }
            return enableProtectionButton
        }
        if !vault.hasSecrets {
            guard !bannerAddSecretButton.isHidden, bannerAddSecretButton.isEnabled else {
                return nil
            }
            return bannerAddSecretButton
        }
        return nil
    }

    private func applyInitialFocus(
        for vault: OnboardingReadinessSnapshot.VaultReadiness,
        preferSetupAction: Bool = false
    ) {
        guard view.window?.attachedSheet == nil else { return }
        guard !setupBanner.isHidden else {
            view.window?.makeFirstResponder(table)
            return
        }
        if preferSetupAction, let setupButton = activeSetupActionButton(for: vault) {
            view.window?.makeFirstResponder(setupButton)
            return
        }
        switch vault.initialFocusTarget {
        case .enableProtection where !enableProtectionButton.isHidden && enableProtectionButton.isEnabled:
            view.window?.makeFirstResponder(enableProtectionButton)
        case .addSecret where !bannerAddSecretButton.isHidden && bannerAddSecretButton.isEnabled:
            view.window?.makeFirstResponder(bannerAddSecretButton)
        case .enableProtection, .addSecret, .secretsTable:
            view.window?.makeFirstResponder(table)
        }
    }

    private func handleBiometryPreferenceUpdated() {
        let secretCount = store.loadSecrets().count
        let readiness = readinessCoordinator.refresh(secretCountOverride: secretCount)
        refreshLockStatus()
        refreshSetupBanner(snapshot: readiness)
        activeProtectionPopoverController?.refreshState()
        onBiometryPreferenceChanged?()
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
    }

    private func applyVaultOperationState(_ state: SecretVaultOperationCoordinator.State) {
        let busy = state != .idle
        refreshBusySpinner(vaultState: state)
        if busy {
            let disablingButtons: [NSView] = [
                exportVaultButton,
                restoreVaultButton,
                bannerRestoreButton,
                bannerResetButton,
                enableProtectionButton,
                noticeBanner.actionButtonForTesting
            ].compactMap { $0 }
            let fallbackCandidates: [NSView] = secrets.isEmpty
                ? [actionButtons.first, table, search, lockStatusButton].compactMap { $0 }
                : [table, actionButtons.first, search, lockStatusButton].compactMap { $0 }
            for button in disablingButtons {
                vaultAccessibilityCoordinator.restoreFocus(
                    to: fallbackCandidates,
                    whenHiding: button
                )
            }
        }
        exportVaultButton?.isEnabled = !busy
        restoreVaultButton?.isEnabled = !busy
        bannerRestoreButton?.isEnabled = !busy
        bannerResetButton?.isEnabled = !busy
        enableProtectionButton.isEnabled = !busy
        noticeBanner.actionButtonForTesting.isEnabled = !busy
        rebuildKeyViewLoop()
    }

    private func applyCopyResolvingState(_ resolving: Bool) {
        guard resolving != isCopyingSecret else { return }
        if resolving {
            if let copyButton, let window = copyButton.window, window.firstResponder === copyButton {
                copyButtonHadFocusBeforeCopy = true
                vaultAccessibilityCoordinator.restoreFocus(
                    to: [table, actionButtons.first, search].compactMap { $0 },
                    whenHiding: copyButton
                )
            } else {
                copyButtonHadFocusBeforeCopy = false
            }
            isCopyingSecret = true
            copyButton?.title = loc.s("secrets.value.authenticating")
            copyButton?.setSymbol(nil)
            refreshActions()
            refreshBusySpinner()
            rebuildKeyViewLoop()
        } else {
            isCopyingSecret = false
            copyButton?.title = loc.s("menu.copySecret")
            copyButton?.setSymbol("doc.on.doc")
            refreshActions()
            refreshBusySpinner()
            rebuildKeyViewLoop()
            if copyButtonHadFocusBeforeCopy {
                copyButtonHadFocusBeforeCopy = false
                let candidates: [NSView] = [copyButton, table].compactMap { $0 }
                vaultAccessibilityCoordinator.restoreFocus(to: candidates)
            }
        }
    }

    private func refreshBusySpinner(vaultState: SecretVaultOperationCoordinator.State? = nil) {
        let state = vaultState ?? vaultCoordinator.state
        let vaultRunning: Bool
        if case .running = state {
            vaultRunning = true
        } else {
            vaultRunning = false
        }
        let showSpinner = vaultRunning || isCopyingSecret
        if isCopyingSecret, !vaultRunning {
            vaultOperationSpinner.setAccessibilityLabel(loc.s("secrets.value.authenticating"))
        } else {
            // Also names an authorizing operation, which keeps the spinner hidden.
            vaultOperationSpinner.setAccessibilityLabel(
                state.accessibilityStatus.spinnerLabel(loc: loc)
            )
        }
        vaultOperationSpinner.isHidden = !showSpinner
        vaultOperationSpinner.dtBindIndeterminateProgress(isRunning: showSpinner)
        actionBarRowView?.invalidateWrappedLayout()
    }

    @objc private func enableProtectionFromBanner() {
        guard biometricGate.availability().canGate else {
            settingsOpener.open(.touchID)
            return
        }
        vaultCoordinator.requestRequireBiometry(true)
    }

    @objc private func lockStatusTapped() {
        if protectionPopoverPresenter.isShown {
            closeProtectionPopover()
            return
        }
        openProtectionPopover()
    }

    private func openProtectionPopover() {
        let lockdownCoordinator: SecretSessionLockdownCoordinator
        if biometricGate === BiometricGate.shared,
           secretClipboard === SecretClipboard.shared {
            lockdownCoordinator = .shared
        } else {
            lockdownCoordinator = SecretSessionLockdownCoordinator(
                biometricGate: biometricGate,
                secretClipboard: secretClipboard
            )
        }
        let controller = SecretProtectionPopoverController(
            coordinator: vaultCoordinator,
            biometricGate: biometricGate,
            defaults: defaults,
            loc: loc,
            lockdownCoordinator: lockdownCoordinator,
            onOpenPreferences: { [weak self] in
                self?.openPreferencesSnippets()
            },
            onDismiss: { [weak self] handoffToAnotherWindow in
                self?.closeProtectionPopover(handoffToAnotherWindow: handoffToAnotherWindow)
            }
        )
        protectionPopoverPresenter.present(
            contentViewController: controller,
            relativeTo: lockStatusButton,
            preferredEdge: .maxY,
            fallbackResponder: lockStatusButton,
            focusCandidates: { [weak controller] in
                controller?.focusCandidates ?? []
            }
        )
    }

    func closeProtectionPopover(handoffToAnotherWindow: Bool = false) {
        protectionPopoverPresenter.close(handoffToAnotherWindow: handoffToAnotherWindow)
    }

    private func openPreferencesSnippets() {
        if let onOpenPreferences {
            onOpenPreferences()
        } else {
            PreferencesWindowController.shared.show(tab: .snippets, hotkeyManager: nil)
        }
    }

    @objc private func librarySyncTapped() { openPreferencesSnippets() }

    private func applyVaultHealthBanner(_ condition: VaultCondition?) {
        let keychainLocked = vaultMonitor.snapshot.keychainLocked
        // A lost or damaged key needs Restore or Reset, which only the key banner offers.
        let isKeyProblem: Bool
        if case .keyUnusable = condition { isKeyProblem = true } else { isKeyProblem = false }
        // The key status read earlier is out of date once the vault changes. Keeping it offered a
        // reset for a vault that had just been repaired.
        let vaultChanged = condition != lastVaultCondition || keychainLocked != lastKeychainLocked
        lastVaultCondition = condition
        lastKeychainLocked = keychainLocked
        if vaultChanged {
            lastKeyEpochHealth = secretStore.vaultHealth()
            refreshVaultSyncStatus()
            if hasCompletedInitialLoad { refreshMissingValues(for: store.loadSecrets()) }
        }
        if keychainLocked {
            // Everything else the probe says about a locked keychain is a guess, so this comes
            // first and offers the one thing that settles it.
            vaultBanner.show(
                VaultHealthBannerView.Content(
                    message: loc.s("vault.banner.keychainLocked"),
                    actionTitle: loc.s("vault.recovery.unlockKeychain"),
                    actionSymbol: "lock.open",
                    symbol: "lock.fill",
                    tint: DevTypeTheme.statusOrange
                ),
                onAction: { [weak self] in
                    self?.unlockKeychain { [weak self] _ in self?.vaultMonitor.refresh() }
                }
            )
            applyKeyEpochBanner()
            return
        }
        vaultBanner.apply(isKeyProblem ? nil : condition, loc: loc) { [weak self] in
            guard let self else { return }
            if let onOpenVaultRecovery = self.onOpenVaultRecovery {
                onOpenVaultRecovery()
            } else {
                VaultRecoverySheet.present(
                    from: self.view.window,
                    monitor: self.vaultMonitor,
                    store: self.secretStore,
                    loc: self.loc,
                    vaultCoordinator: self.vaultCoordinator,
                    unlockKeychain: self.unlockKeychain
                )
            }
        }
        // The banner slot holds one banner: a vault-health banner hides the lower-priority ones.
        applyKeyEpochBanner()
    }

    func refreshVaultSyncStatus() {
        let syncStatus = secretStore.vaultSyncStatus()
        vaultSyncSwitch.state = syncStatus.isSyncEnabled ? .on : .off
        switch syncStatus.readiness {
        case .enabled, .availableNotEnabled:
            vaultSyncSwitch.isEnabled = true
        case .unavailableUnprovisioned, .unavailableRuntime:
            vaultSyncSwitch.isEnabled = false
        }
        // This build can never share the key, so library sync is the only way between Macs.
        let canNeverShareKey = syncStatus.readiness == .unavailableUnprovisioned
        vaultSyncSwitch.isHidden = canNeverShareKey
        librarySyncButton.style = canNeverShareKey ? .primary : .secondary
        refreshLibrarySyncSummary()

        switch syncStatus.keyEpochStatus {
        case .keyFingerprintMismatch:
            vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vaultSync.status.mismatch")
            vaultSyncSubtitleLabel.textColor = DevTypeTheme.statusOrange
        case .missingKeyWithSealedEntries:
            vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vaultSync.status.missingKey")
            vaultSyncSubtitleLabel.textColor = DevTypeTheme.statusOrange
        case .keyUnreadable:
            vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vault.banner.unreadableKey")
            vaultSyncSubtitleLabel.textColor = DevTypeTheme.statusOrange
        case .empty, .matched, .legacyUntagged, .unreadableArchive:
            vaultSyncSubtitleLabel.textColor = DevTypeTheme.textSecondary
            switch syncStatus.readiness {
            case .enabled:
                vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vaultSync.status.synced")
            case .availableNotEnabled:
                vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vaultSync.status.paused")
            case .unavailableUnprovisioned, .unavailableRuntime:
                vaultSyncSubtitleLabel.stringValue = loc.s("secrets.vaultSync.status.unprovisioned")
            }
        }

        if syncStatus.keyEpochStatus == .keyUnreadable {
            keyGuardBadge.update(text: loc.s("vault.status.needsAttention"), tint: DevTypeTheme.statusOrange)
        } else if syncStatus.keyEpochStatus.isWarning {
            keyGuardBadge.update(text: loc.s("secrets.keyGuard.mismatch"), tint: DevTypeTheme.statusOrange)
        } else {
            keyGuardBadge.update(text: loc.s("secrets.keyGuard.active"), tint: DevTypeTheme.statusGreen)
        }
        actionBarRowView?.invalidateWrappedLayout()
        // The library button's style, and so its width, changes above.
        vaultSyncButtonBar?.invalidateLayout()
        rebuildKeyViewLoop()
    }

    private func refreshLibrarySyncSummary() {
        let packageURL = store.activePackageURL
        let presentation = SecretSyncStatusPresentation(
            hasPackage: packageURL != nil,
            hasVault: packageURL.map(SecretSyncVault.hasSyncVault(in:)) ?? false,
            isUnlocked: packageURL.map(SecretSyncVault.isUnlocked(for:)) ?? false,
            state: .idle,
            availability: biometricGate.availability()
        )
        librarySyncLabel.stringValue = loc.s(presentation.summaryKey)
    }

    @objc private func vaultSyncToggled() {
        if vaultSyncSwitch.state == .on {
            switch secretStore.enableVaultSync() {
            case .migratedToICloud, .alreadySynced:
                break
            case .unavailable:
                vaultSyncSwitch.state = .off
            case .failed(let osStatus):
                vaultSyncSwitch.state = .off
                DevTypeAlert.present(
                    title: loc.s("secrets.vaultSync.enableFailed.title"),
                    message: loc.s("secrets.vaultSync.enableFailed.message", "\(osStatus)"),
                    style: .warning,
                    buttons: [loc.s("common.ok")],
                    window: view.window
                ) { _ in }
            }
        } else if !secretStore.disableVaultSync() {
            status.stringValue = loc.s("secrets.vaultSync.disableFailed.message")
            status.isHidden = false
            vaultAccessibilityCoordinator.announceError(key: "secrets.vaultSync.disableFailed.message")
        }
        refreshVaultSyncStatus()
    }

    @objc private func showVaultSyncDetails() {
        let syncStatus = secretStore.vaultSyncStatus()
        DevTypeAlert.present(
            title: loc.s("secrets.vaultSync.details.title"),
            message: loc.s(
                "secrets.vaultSync.details.message",
                syncStatus.tier.rawValue,
                syncStatus.syncDiagnosticLabel,
                syncStatus.keyEpochStatus.diagnosticLabel
            ),
            style: syncStatus.keyEpochStatus.isWarning ? .warning : .informational,
            buttons: [loc.s("common.ok"), loc.s("secrets.vaultSync.resetVault")],
            window: view.window
        ) { [weak self] index in
            guard index == 1 else { return }
            self?.confirmResetVault()
        }
    }

    /// The details alert offers the same reset as the key-epoch banner: one confirmation, one
    /// store call (`SecretVaultFlow.beginReset`), whichever button started it.
    private func confirmResetVault() {
        resetVaultTapped()
    }

    func refreshLockStatus(state overrideState: BiometricGate.LockState? = nil) {
        let state = overrideState ?? biometricGate.lockState()
        switch state {
        case .locked:
            let text: String
            switch biometricGate.availability() {
            case .biometry(let name):
                text = loc.s("secrets.lockStatus.required", name)
            case .passwordOnly, .unavailable:
                text = loc.s("secrets.lockStatus.passwordRequired")
            }
            lockStatusButton.update(text: text, tint: DevTypeTheme.statusOrange)
            stopCountdownTimer()
        case .unlocked(let expiresAt):
            let remaining = expiresAt.timeIntervalSince(clock())
            guard remaining > 0 else {
                refreshLockStatus(state: .locked)
                return
            }
            let seconds = max(1, Int(ceil(remaining)))
            lockStatusButton.update(
                text: loc.s("secrets.lockStatus.unlocked", "\(seconds)"),
                tint: DevTypeTheme.statusGreen
            )
            if isViewVisible {
                startCountdownTimerIfNeeded()
            } else {
                stopCountdownTimer()
            }
        case .disabled:
            lockStatusButton.update(text: loc.s("secrets.lockStatus.disabled"), tint: DevTypeTheme.statusGray)
            stopCountdownTimer()
        case .unavailable:
            lockStatusButton.update(text: loc.s("secrets.lockStatus.unavailable"), tint: DevTypeTheme.statusGray)
            stopCountdownTimer()
        }
        activeProtectionPopoverController?.refreshState()
    }

    private func startCountdownTimerIfNeeded() {
        guard countdownTimer == nil else { return }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshLockStatus()
        }
    }

    private func stopCountdownTimer() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    func refreshClipboardAction() {
        let shouldHide = !secretClipboard.hasOutstandingSecret
        if shouldHide && !clearClipboardButton.isHidden {
            let fallbackCandidates: [NSView] = secrets.isEmpty
                ? [actionButtons.first, table].compactMap { $0 }
                : [table, actionButtons.first].compactMap { $0 }
            vaultAccessibilityCoordinator.restoreFocus(
                to: fallbackCandidates,
                whenHiding: clearClipboardButton
            )
        }
        clearClipboardButton.isHidden = shouldHide
        if clearClipboardButton.isHidden {
            clearClipboardButton.nextKeyView = nil
        }
        rebuildKeyViewLoop()
    }

    private func attachFocusManager(to window: NSWindow) {
        focusManager.attach(
            to: window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in
                self?.table
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    private func focusSections() -> [[NSView]] {
        // Matches visual top-to-bottom stack order: header lock pill -> always-present sync bar ->
        // whichever single banner occupies the banner slot -> search -> list -> empty CTA -> actions -> footer.
        var chain: [NSView] = [
            lockStatusButton,
            vaultSyncDetailsButton,
            vaultSyncSwitch,
            librarySyncButton
        ]
        chain.append(contentsOf: vaultBanner.focusableButtons)
        if !keyEpochBanner.isHidden {
            if let bannerRestoreButton { chain.append(bannerRestoreButton) }
            if let bannerResetButton { chain.append(bannerResetButton) }
        }
        chain.append(contentsOf: noticeBanner.focusableButtons)
        if !setupBanner.isHidden {
            chain.append(contentsOf: [enableProtectionButton, bannerAddSecretButton])
        }
        chain.append(contentsOf: [search, table])
        if let cta = emptyState.focusableCTAButton {
            chain.append(cta)
        }
        chain.append(clearClipboardButton)
        chain.append(contentsOf: actionButtons)
        chain.append(contentsOf: vaultButtons)
        if let repairButton {
            chain.append(repairButton)
        }
        return [chain]
    }

    private func rebuildKeyViewLoop() {
        focusManager.configure(
            window: isViewLoaded ? view.window : nil,
            rootView: isViewLoaded ? view : nil,
            preferredInitialFirstResponder: { [weak self] in
                self?.table
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    /// The key-epoch banner (#248): a missing, mismatched, unreadable or malformed master key
    /// beside sealed secrets, with Restore / Reset actions. It shares the single banner slot:
    /// a vault-health / recovery banner outranks it, and it outranks the setup banner.
    func refreshVaultHealthBanner(health overrideHealth: SecretVaultHealth? = nil) {
        let health = overrideHealth ?? secretStore.vaultHealth()
        lastKeyEpochHealth = health
        applyKeyEpochBanner()
    }

    private func applyKeyEpochBanner() {
        let health = lastKeyEpochHealth
        keyEpochBannerLabel.stringValue = health.bannerText(loc: loc) ?? ""
        keyEpochBanner.isHidden = !health.needsRecovery || !vaultBanner.isHidden
        if keyEpochBanner.isHidden {
            bannerRestoreButton?.nextKeyView = nil
            bannerResetButton?.nextKeyView = nil
        }
        refreshSetupBanner()
    }

    @objc private func clearClipboardTapped() {
        if let onClearClipboard {
            onClearClipboard()
        } else {
            let outcome = secretClipboard.clearIfStillOurs()
            let key: String
            let symbol: String
            switch outcome {
            case .cleared:
                key = "secret.clipboard.cleared.toast"
                symbol = "checkmark.shield.fill"
            case .supersededByUser:
                key = "secret.clipboard.superseded.toast"
                symbol = "info.circle.fill"
            case .nothingToClear:
                key = "secret.clipboard.nothingToClear.toast"
                symbol = "info.circle.fill"
            }
            ToastPanel.show(loc.s(key), symbol: symbol)
        }
        refreshClipboardAction()
    }

    @objc private func reload() {
        let selectionSnapshot = listErgonomics.captureSelection(in: table) { row in
            secrets.indices.contains(row) ? secrets[row].id : nil
        }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = store.loadSecrets()
        let readiness = readinessCoordinator.refresh(secretCountOverride: all.count)
        refreshSetupBanner(snapshot: readiness)
        secrets = all.filter {
            query.isEmpty || ([$0.title, $0.label] + $0.tags).contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        table.reloadData()
        let liveIDs = Set(all.map(\.id))
        let removedPendingIDs = pendingDeletionClampIDs.subtracting(liveIDs)
        pendingDeletionClampIDs.subtract(removedPendingIDs)
        listErgonomics.restoreSelection(
            in: table,
            snapshot: selectionSnapshot,
            newIDs: secrets.map(\.id),
            clampWhenRemoved: !removedPendingIDs.isDisjoint(with: selectionSnapshot.ids)
        )
        refreshActions()
        let emptyKeys = applyEmptyState(hasAnySecret: !all.isEmpty, isSearching: !query.isEmpty)
        rebuildKeyViewLoop()
        if hasCompletedInitialLoad {
            vaultAccessibilityCoordinator.announceSearchResults(
                count: secrets.count,
                emptyTitleKey: emptyKeys?.titleKey,
                emptySubtitleKey: emptyKeys?.subtitleKey
            )
        }
        let previousStatus = status.stringValue
        if store.isLibraryReadFailed {
            status.stringValue = loc.s("secrets.save.failed")
            if status.stringValue != previousStatus {
                vaultAccessibilityCoordinator.announceError(key: "secrets.save.failed")
            }
        } else if store.pendingSecretCleanupCount > 0 {
            status.stringValue = loc.s("secrets.cleanup.pending")
            if status.stringValue != previousStatus {
                vaultAccessibilityCoordinator.announceError(
                    key: "secrets.cleanup.pending",
                    priority: .medium
                )
            }
        } else {
            status.stringValue = ""
        }
        status.isHidden = status.stringValue.isEmpty
        applyVaultHealthBanner(vaultMonitor.condition)
        refreshVaultSyncStatus()
        refreshBackupStatus(for: all)
        refreshMissingValues(for: all)
    }

    /// Two different empty lists. "You have none yet" invites adding one; "none match" invites
    /// changing the query — offering "Add Secret" to someone whose search simply missed would be
    /// answering a question they did not ask.
    private func applyEmptyState(hasAnySecret: Bool, isSearching: Bool) -> (titleKey: String, subtitleKey: String)? {
        emptyState.isHidden = !secrets.isEmpty
        guard secrets.isEmpty else { return nil }
        let searching = isSearching && hasAnySecret
        let titleKey = searching ? "secrets.empty.noMatch.title" : "secrets.empty.title"
        let subtitleKey = searching ? "secrets.empty.noMatch.subtitle" : "secrets.empty.subtitle"
        let title = loc.s(titleKey)
        let subtitle = loc.s(subtitleKey)
        emptyState.configure(
            title: title,
            subtitle: subtitle,
            ctaTitle: searching ? nil : loc.s("secrets.add"),
            target: self,
            action: #selector(addSecret)
        )
        return (titleKey, subtitleKey)
    }

    private func refreshActions() {
        // Disabling a focused button makes AppKit jump to the next key view (the search field
        // when keyboard navigation is off), so hand focus to the list first.
        if selection == nil, let window = view.window,
           let focused = KeyViewLoopCoordinator.resolvedFocusedView(in: window),
           selectionButtons.contains(where: { $0 === focused }) {
            window.makeFirstResponder(table)
        }
        for button in selectionButtons { button.isEnabled = selection != nil }
        copyButton?.isEnabled = !isCopyingSecret && !secretAccessCoordinator.isResolving && selection?.enabled == true
        // No explicit rebuild: `focusManager` observes these buttons' `isEnabled` and coalesces
        // the selection-driven changes into one reactive rebuild (and focus repair).
    }

    func tableViewSelectionDidChange(_ notification: Notification) { refreshActions() }

    private var selection: SecretModel? {
        secrets.indices.contains(table.selectedRow) ? secrets[table.selectedRow] : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { secrets.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard secrets.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("secretRow")
        let cell: SecretRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SecretRowView {
            cell = reused
        } else {
            cell = SecretRowView()
            cell.identifier = identifier
        }
        let secret = secrets[row]
        cell.configure(secret, isMissingValue: missingValueIDs.contains(secret.id), loc: loc)
        return cell
    }

    @objc func addSecret() {
        guard let window = view.window else { return }
        SecretEditorSheet.present(
            from: window,
            existing: nil,
            store: store,
            checklistStore: checklistStore,
            biometricGate: biometricGate,
            defaults: defaults,
            secretAccessCoordinator: secretAccessCoordinator,
            vaultAccessibilityCoordinator: vaultAccessibilityCoordinator,
            vaultCoordinator: vaultCoordinator
        )
    }

    @objc private func editSecret() {
        guard let secret = selection, let window = view.window else { return }
        SecretEditorSheet.present(
            from: window,
            existing: secret,
            store: store,
            checklistStore: checklistStore,
            biometricGate: biometricGate,
            defaults: defaults,
            secretAccessCoordinator: secretAccessCoordinator,
            vaultAccessibilityCoordinator: vaultAccessibilityCoordinator,
            vaultCoordinator: vaultCoordinator
        )
    }

    @objc func copy(_ sender: Any?) {
        guard view.window?.firstResponder === table else { return }
        copySecret()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(NSText.copy(_:)) {
            return !isCopyingSecret
                && !secretAccessCoordinator.isResolving
                && view.window?.firstResponder === table
                && selection?.enabled == true
        }
        return true
    }

    @objc private func copySecret() {
        guard !isCopyingSecret,
              !secretAccessCoordinator.isResolving,
              let secret = selection,
              secret.enabled,
              store.loadSecrets().contains(secret) else { return }
        onCopy(secret)
    }

    @objc private func repairStorage() { onRepair() }

    @objc private func exportVaultTapped() {
        vaultCoordinator.beginExport(from: view.window)
    }

    @objc private func restoreVaultTapped() {
        vaultCoordinator.beginRestore(from: view.window)
    }

    @objc private func resetVaultTapped() {
        vaultCoordinator.beginReset(from: view.window)
    }

    @objc private func deleteSecret() {
        guard let secret = selection else { return }
        DevTypeAlert.present(
            title: loc.s("secrets.delete"),
            message: loc.s("manager.delete.confirm.secret", secret.displayTitle),
            style: .warning,
            buttons: [loc.s("secrets.delete"), loc.s("common.cancel")],
            window: view.window
        ) { [weak self] index in
            guard index == 0, let self else { return }
            self.performDelete(of: secret)
        }
    }

    func performDelete(
        of secret: SecretModel,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) {
        pendingDeletionClampIDs.insert(secret.id)
        store.mutateGroupsAsync(
            { groups in
                SecretLibraryEdit.applying(nil, replacing: secret, to: &groups)
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.reload()
                // Whatever the outcome, this delete no longer owns a pending clamp: a save was seen
                // by the reload above, and a refused save must not clamp a later, unrelated reload.
                self.pendingDeletionClampIDs.remove(secret.id)
                switch result {
                case .saved:
                    SecretSyncVault.recordLocalDeletion(
                        id: secret.id,
                        packageURL: self.store.activePackageURL,
                        secretStore: self.secretStore
                    )
                    self.listErgonomics.announceImmediate(
                        "\(self.loc.s("secrets.delete")): \(secret.displayTitle)",
                        priority: .medium,
                        deduplicate: false
                    )
                    self.store.requestOrphanSecretCleanupRetry { [weak self] _ in
                        DispatchQueue.main.async { self?.reload() }
                    }
                    if let packageURL = self.store.activePackageURL,
                       SecretSyncVault.isUnlocked(for: packageURL),
                       SecretSyncVault.hasSyncVault(in: packageURL) {
                        let snippetStore = self.store
                        let secretStore = self.secretStore
                        snippetStore.mutationQueue.async {
                            do {
                                _ = try SecretSyncVault.pushLocalChangesIfUnlocked(
                                    in: packageURL,
                                    snippetStore: snippetStore,
                                    secretStore: secretStore
                                )
                            } catch {
                                DevTypeLog.store.error(
                                    "[SecretSyncVault] Auto-push after delete failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                                )
                            }
                        }
                    }
                case .unchanged:
                    self.store.requestOrphanSecretCleanupRetry { [weak self] _ in
                        DispatchQueue.main.async { self?.reload() }
                    }
                case .rejected, .refused:
                    let message = self.loc.s("secrets.save.failed")
                    self.status.stringValue = message
                    self.status.isHidden = false
                    self.vaultAccessibilityCoordinator.announceError(
                        key: "secrets.save.failed",
                        priority: .high,
                        deduplicate: false
                    )
                }
                completion?(result)
            }
        )
    }
}
