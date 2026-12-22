import AppKit
import ExpanderEngine

/// Localized, user-facing projection of the engine's diagnostic state.
///
/// `EngineDisplayStatus` deliberately retains its stable English strings for logs and support
/// bundles. AppKit must not render those diagnostic strings directly: doing so left the menu-bar
/// tooltip and Permission Recovery summary in English after the user selected Korean or Japanese.
struct EngineDisplayPresentation: Equatable {
    let statusName: String
    let toolTip: String

    /// - Parameter injectIssueIsSafeRefusal: the last expansion was *refused by a guard that was
    ///   working* — the erase precondition held, the target moved, Secure Input was up — rather
    ///   than failing. Both states deserve the urgent badge, but only one of them is a failure,
    ///   and calling a correct safety decision "failed" is what sends users hunting for a broken
    ///   engine that is in fact healthy.
    init(
        display: EngineDisplayStatus,
        snapshot: PermissionSnapshot,
        urgentInject: Bool,
        injectIssueIsSafeRefusal: Bool = false,
        isFrontmostAppMuted: Bool = false,
        onboardingPosture: OnboardingPosture = .completedFull,
        temporaryPauseMode: TemporaryPauseMode? = nil,
        now: Date = Date(),
        loc: LocalizationManager = .shared
    ) {
        let isSetupDeferred = onboardingPosture == .deferred
        statusName = Self.statusName(
            for: display,
            urgentInject: urgentInject,
            isInsertionDegraded: snapshot.isDegradedInject,
            isFrontmostAppMuted: isFrontmostAppMuted,
            onboardingPosture: onboardingPosture,
            temporaryPauseMode: temporaryPauseMode,
            now: now,
            loc: loc
        )
        let permissionCopy = PermissionCopy.localized(using: loc)

        switch display {
        case .needsPermissions:
            let missing = permissionCopy.missingCapabilityNames(snapshot)
            if isSetupDeferred {
                if missing.isEmpty {
                    toolTip = loc.s("status.tooltip.setupIncomplete.generic")
                } else {
                    var text = loc.s(
                        "status.tooltip.setupIncomplete",
                        permissionCopy.missingCapabilitiesSummary(snapshot)
                    )
                    if !snapshot.canListenTap || !snapshot.canUseAX {
                        text += " " + loc.s("status.tooltip.eventTapRequirements")
                    }
                    toolTip = text
                }
            } else if missing.isEmpty {
                toolTip = loc.s("status.tooltip.needsPermissions.generic")
            } else {
                var text = loc.s(
                    "status.tooltip.needsPermissions",
                    permissionCopy.missingCapabilitiesSummary(snapshot)
                )
                if !snapshot.canListenTap || !snapshot.canUseAX {
                    text += " " + loc.s("status.tooltip.eventTapRequirements")
                }
                toolTip = text
            }
        case .tapFailed:
            toolTip = permissionCopy.tapCreateFailedDespiteListenGuidance
        case .paused:
            switch temporaryPauseMode {
            case .timed(let until):
                let remainingMinutes = max(1, Int(ceil(until.timeIntervalSince(now) / 60.0)))
                toolTip = loc.s("status.tooltip.paused.timed", remainingMinutes)
            case .untilAppSwitch:
                toolTip = loc.s("status.tooltip.paused.untilAppSwitch")
            case .skipNextExpansion, .none:
                toolTip = loc.s("status.tooltip.paused")
            }
        case .secure:
            toolTip = loc.s("status.secure.copyHelp", loc.s("menu.copySecret"))
        case .active:
            if urgentInject {
                toolTip = loc.s(
                    injectIssueIsSafeRefusal
                        ? "status.tooltip.injectRefused"
                        : "status.tooltip.injectIssue"
                )
            } else if isSetupDeferred {
                toolTip = loc.s("status.tooltip.setupIncomplete.generic")
            } else if snapshot.isDegradedInject {
                toolTip = loc.s(
                    "status.tooltip.degraded",
                    permissionCopy.missingCapabilitiesSummary(snapshot)
                )
            } else if isFrontmostAppMuted {
                toolTip = loc.s("status.tooltip.muted")
            } else if temporaryPauseMode == .skipNextExpansion {
                toolTip = loc.s("status.tooltip.skipNext")
            } else {
                toolTip = loc.s("status.tooltip.active")
            }
        }
    }

    static func statusName(
        for display: EngineDisplayStatus,
        urgentInject: Bool,
        isInsertionDegraded: Bool = false,
        isFrontmostAppMuted: Bool = false,
        onboardingPosture: OnboardingPosture = .completedFull,
        temporaryPauseMode: TemporaryPauseMode? = nil,
        now: Date = Date(),
        loc: LocalizationManager = .shared
    ) -> String {
        if urgentInject, display == .active { return loc.s("status.injectIssue") }
        let isSetupDeferred = onboardingPosture == .deferred
        switch display {
        case .active:
            if isSetupDeferred { return loc.s("status.setupIncomplete") }
            if isInsertionDegraded { return loc.s("status.insertionLimited") }
            if isFrontmostAppMuted { return loc.s("status.muted") }
            if temporaryPauseMode == .skipNextExpansion { return loc.s("status.skipNext") }
            return loc.s("status.active")
        case .secure: return loc.s("status.secure")
        case .paused:
            switch temporaryPauseMode {
            case .timed(let until):
                let remainingMinutes = max(1, Int(ceil(until.timeIntervalSince(now) / 60.0)))
                return loc.s("status.paused.timed", remainingMinutes)
            case .untilAppSwitch:
                return loc.s("status.paused.untilAppSwitch")
            case .skipNextExpansion, .none:
                return loc.s("status.paused")
            }
        case .needsPermissions:
            return loc.s(isSetupDeferred ? "status.setupIncomplete" : "status.needsPermissions")
        case .tapFailed: return loc.s("status.tapFailed")
        }
    }
}

/// What the menu bar says about the snippet library and the secret vault, the two stores that can
/// need the user while the engine itself is fine. `nil` when both are healthy.
struct StorageNotice {
    /// Names one problem: a blocking one before an advisory one, the library before the vault.
    let statusName: String
    /// Describes every problem, library first.
    let details: [String]

    init?(library: LibraryCondition?, vault: VaultCondition?, loc: LocalizationManager) {
        var problems: [(name: String, detail: String, isBlocking: Bool)] = []
        if let library {
            let detail = library.bannerText(loc: loc) + " " + loc.s("status.tooltip.libraryRecovery")
            problems.append((loc.s("status.libraryNeedsAttention"), detail, library.isBlocking))
        }
        if let vault {
            problems.append((vault.statusName(loc: loc), vault.bannerText(loc: loc), vault.isBlocking))
        }
        guard let named = problems.first(where: \.isBlocking) ?? problems.first else { return nil }
        statusName = named.name
        details = problems.map(\.detail)
    }

    static func append(_ notice: StorageNotice?, to text: String, separator: String) -> String {
        ([text] + (notice?.details ?? [])).joined(separator: separator)
    }
}

/// The menu's copy affordance is independent of engine permission/pause diagnostics:
/// choosing a secret uses the existing authenticated clipboard path, not the event tap.
struct StatusItemPresentation {
    let statusName: String
    let statusColor: NSColor
    let headerStatusName: String
    let headerStatusColor: NSColor
    let needsAttention: Bool
    let offersCopySecret: Bool
    let offersStopSpeaking: Bool
    let title: String
    let image: NSImage
    let toolTip: String
    let accessibilityValue: String
    let accessibilityHelp: String
    private let accessibilityLabel: String

    init(
        display: EngineDisplayStatus,
        snapshot: PermissionSnapshot,
        isSecureInputActive: Bool,
        speechState: SpeechPlaybackState = .idle,
        isFrontmostAppMuted: Bool = false,
        urgentInject: Bool,
        libraryCondition: LibraryCondition? = nil,
        vaultCondition: VaultCondition? = nil,
        differentiateWithoutColor: Bool,
        highlighted: Bool,
        injectIssueIsSafeRefusal: Bool = false,
        onboardingPosture: OnboardingPosture = .completedFull,
        temporaryPauseMode: TemporaryPauseMode? = nil,
        now: Date = Date(),
        loc: LocalizationManager = .shared
    ) {
        let isSetupDeferred = onboardingPosture == .deferred
        let storage = StorageNotice(library: libraryCondition, vault: vaultCondition, loc: loc)
        let urgent = urgentInject || snapshot.isDegradedInject
        let isMutedActive = display == .active && !urgent && !isSetupDeferred && isFrontmostAppMuted
        let enginePresentation = EngineDisplayPresentation(
            display: display,
            snapshot: snapshot,
            urgentInject: urgentInject,
            injectIssueIsSafeRefusal: injectIssueIsSafeRefusal,
            isFrontmostAppMuted: isMutedActive,
            onboardingPosture: onboardingPosture,
            temporaryPauseMode: temporaryPauseMode,
            now: now,
            loc: loc
        )
        statusName = enginePresentation.statusName
        statusColor = Self.statusColor(
            for: display,
            urgent: urgent,
            isFrontmostAppMuted: isMutedActive,
            isSetupDeferred: isSetupDeferred
        )
        switch speechState {
        case .idle:
            headerStatusName = statusName
            headerStatusColor = statusColor
        case .speaking:
            headerStatusName = loc.s("status.speaking")
            headerStatusColor = DevTypeTheme.statusBlue
        case .paused:
            headerStatusName = loc.s("status.paused")
            headerStatusColor = DevTypeTheme.statusGray
        }
        needsAttention = display.requiresAction || urgent || isSetupDeferred
        offersCopySecret = isSecureInputActive
        offersStopSpeaking = !isSecureInputActive && speechState.isActive
        accessibilityLabel = loc.s("ax.status.item")

        if offersCopySecret {
            let action = loc.s("menu.copySecret")
            title = " \(action)"
            // A template follows light/dark and selected menu appearances automatically.
            // The text remains usable even if the system cannot provide the key symbol.
            image = DevTypeTheme.menuIcon("key.fill", description: action)
                ?? DevTypeTheme.statusItemImage(badge: nil, highlighted: highlighted, accessibilityLabel: action)
            let help = loc.s("status.secure.copyHelp", action)
            let showsSeparateDiagnosis = needsAttention && enginePresentation.toolTip != help
            let diagnosis = showsSeparateDiagnosis ? "\(help)\n\(enginePresentation.toolTip)" : help
            toolTip = StorageNotice.append(storage, to: diagnosis, separator: "\n")
            accessibilityValue = action
            accessibilityHelp = StorageNotice.append(
                storage,
                to: showsSeparateDiagnosis ? "\(help) \(statusName). \(enginePresentation.toolTip)" : help,
                separator: " "
            )
        } else if offersStopSpeaking {
            let action = loc.s("menu.stopSpeaking")
            let isPaused = speechState == .paused
            let symbolName = isPaused ? "pause.circle" : "speaker.wave.2.fill"
            title = " \(action)"
            image = DevTypeTheme.menuIcon(symbolName, description: action)
                ?? DevTypeTheme.statusItemImage(badge: nil, highlighted: highlighted, accessibilityLabel: action)
            let help = loc.s(
                isPaused ? "status.speaking.pausedStopHelp" : "status.speaking.stopHelp",
                action
            )
            let showsSeparateDiagnosis = needsAttention && enginePresentation.toolTip != help
            let diagnosis = showsSeparateDiagnosis ? "\(help)\n\(enginePresentation.toolTip)" : help
            toolTip = StorageNotice.append(storage, to: diagnosis, separator: "\n")
            accessibilityValue = action
            accessibilityHelp = StorageNotice.append(
                storage,
                to: showsSeparateDiagnosis ? "\(help) \(statusName). \(enginePresentation.toolTip)" : help,
                separator: " "
            )
        } else {
            // The engine is fine but the library or vault is not: name that. The attention badge
            // beside "Active" read as unfinished setup. `statusName` stays the engine's state.
            let engineNeedsAttention = urgent || isSetupDeferred
            let buttonStatusName = display == .active && !engineNeedsAttention
                ? storage?.statusName ?? statusName
                : statusName
            let badge: (EngineDisplayStatusKind, NSColor)?
            if display == .active, engineNeedsAttention || storage != nil {
                badge = (.needsPermissions, DevTypeTheme.statusOrange)
            } else if display == .active, !isMutedActive {
                badge = nil
            } else {
                badge = (Self.statusKind(for: display, isFrontmostAppMuted: isMutedActive), statusColor)
            }
            image = DevTypeTheme.statusItemImage(
                badge: badge,
                highlighted: highlighted,
                accessibilityLabel: buttonStatusName
            )
            let showsText = differentiateWithoutColor || needsAttention || storage != nil
            title = showsText ? " \(buttonStatusName)" : ""
            toolTip = StorageNotice.append(storage, to: enginePresentation.toolTip, separator: "\n")
            accessibilityHelp = StorageNotice.append(
                storage,
                to: loc.s("ax.status.item.help", buttonStatusName),
                separator: " "
            )
            accessibilityValue = buttonStatusName
        }
    }

    func apply(to button: NSButton) {
        assertMainThread()
        button.image = image
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.toolTip = toolTip
        button.setAccessibilityRole(offersCopySecret || offersStopSpeaking ? .button : .menuButton)
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityValue(accessibilityValue)
        button.setAccessibilityHelp(accessibilityHelp)
    }

    private static func statusColor(
        for display: EngineDisplayStatus,
        urgent: Bool,
        isFrontmostAppMuted: Bool = false,
        isSetupDeferred: Bool = false
    ) -> NSColor {
        switch display {
        case .active:
            if urgent || isSetupDeferred { return DevTypeTheme.statusOrange }
            return isFrontmostAppMuted ? DevTypeTheme.statusGray : DevTypeTheme.statusGreen
        case .secure:
            return DevTypeTheme.statusBlue
        case .paused:
            return DevTypeTheme.statusGray
        case .needsPermissions:
            return isSetupDeferred ? DevTypeTheme.statusOrange : DevTypeTheme.accent
        case .tapFailed:
            return DevTypeTheme.accent
        }
    }

    /// §5.2: five engine states used to map onto dot colours only.
    /// These three helpers add the non-colour channels: a glyph stamped into the
    /// badge, a localized name spoken by VoiceOver, and an optional text title
    /// beside the icon.
    private static func statusKind(
        for display: EngineDisplayStatus,
        isFrontmostAppMuted: Bool = false
    ) -> EngineDisplayStatusKind {
        switch display {
        case .active: return isFrontmostAppMuted ? .muted : .active
        case .secure: return .secure
        case .paused: return .paused
        case .needsPermissions: return .needsPermissions
        case .tapFailed: return .tapFailed
        }
    }

}

/// Preserve the action the user clicked until menu tracking ends. Opening a menu
/// can itself make a password field resign focus and release Secure Input.
struct StatusItemContext {
    private(set) var menuIsOpen = false
    private(set) var offersCopySecret = false
    private(set) var speechState: SpeechPlaybackState = .idle

    /// Copy Secret retains priority over Stop Speaking when Secure Input is active.
    var offersStopSpeaking: Bool {
        !offersCopySecret && speechState.isActive
    }

    mutating func refresh(secureInputActive: Bool, speechState: SpeechPlaybackState = .idle) {
        offersCopySecret = secureInputActive || (menuIsOpen && offersCopySecret)
        self.speechState = speechState
    }

    mutating func openMenu(secureInputActive: Bool, speechState: SpeechPlaybackState = .idle) {
        menuIsOpen = true
        refresh(secureInputActive: secureInputActive, speechState: speechState)
    }

    mutating func closeMenu(secureInputActive: Bool, speechState: SpeechPlaybackState = .idle) {
        menuIsOpen = false
        refresh(secureInputActive: secureInputActive, speechState: speechState)
    }
}

/// Dispatch the status button's native action before mouse-up can change field focus.
/// A secondary click always preserves access to settings, diagnostics, and the full menu.
final class StatusItemInteraction: NSObject {
    private weak var button: NSButton?
    private let offersCopySecret: () -> Bool
    private let offersStopSpeaking: () -> Bool
    private let openSearchSecrets: () -> Void
    private let stopSpeaking: () -> Void
    private let openMenu: (NSButton) -> Void
    private let canOpenMenu: () -> Bool
    private let loc: LocalizationManager
    private var lastClickEvent: NSEvent?

    init(
        button: NSButton,
        offersCopySecret: @escaping () -> Bool,
        offersStopSpeaking: @escaping () -> Bool = { false },
        openSearchSecrets: @escaping () -> Void,
        stopSpeaking: @escaping () -> Void = {},
        openMenu: @escaping (NSButton) -> Void,
        canOpenMenu: @escaping () -> Bool = { true },
        loc: LocalizationManager = .shared
    ) {
        self.button = button
        self.offersCopySecret = offersCopySecret
        self.offersStopSpeaking = offersStopSpeaking
        self.openSearchSecrets = openSearchSecrets
        self.stopSpeaking = stopSpeaking
        self.openMenu = openMenu
        self.canOpenMenu = canOpenMenu
        self.loc = loc
        super.init()
        button.target = self
        button.action = #selector(activate(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        refreshAccessibilityActions()
    }

    func refreshAccessibilityActions() {
        assertMainThread()
        guard let button else { return }
        let openMenuAction = NSAccessibilityCustomAction(name: loc.s("ax.status.item.openMenu")) { [weak self, weak button] in
            guard let self, let button else { return false }
            return self.showMenu(from: button)
        }
        button.setAccessibilityCustomActions([openMenuAction])
    }

    @discardableResult
    func showMenu() -> Bool {
        assertMainThread()
        guard let button else { return false }
        return showMenu(from: button)
    }

    @discardableResult
    func showMenu(from sender: NSButton) -> Bool {
        assertMainThread()
        guard canOpenMenu() else { return false }
        openMenu(sender)
        return true
    }

    @objc private func activate(_ sender: NSButton) {
        // Programmatic/AX presses can leave the previous mouse event in currentEvent.
        // Only consume a fresh event of a type this button actually dispatches.
        let event = NSApp.currentEvent.flatMap { event in
            guard sender.window != nil, event.window === sender.window,
                  event !== lastClickEvent,
                  event.type == .leftMouseDown || event.type == .rightMouseUp else { return nil as NSEvent? }
            lastClickEvent = event
            return event
        }
        activate(sender, event: event)
    }

    func activate(_ sender: NSButton, event: NSEvent?) {
        assertMainThread()
        let secondaryClick = event?.type == .rightMouseDown || event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if !secondaryClick && offersCopySecret() {
            openSearchSecrets()
        } else if !secondaryClick && offersStopSpeaking() {
            stopSpeaking()
        } else {
            showMenu(from: sender)
        }
    }
}
