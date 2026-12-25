import ExpanderEngine

/// Pure, AppKit-free state machine that maps capability snapshots, coordinator status, identity
/// anomalies, and onboarding context to Permission Recovery presentation copy, CTA emphasis, and
/// collapsed troubleshooting blocks.
enum PermissionRecoveryGuidancePolicy {
    enum State: Equatable, CaseIterable, Sendable {
        case fullyCapable
        case degradedInject
        case tapCreateFailed
        case skippedInputMonitoring
        case missingCapabilities
        case postRequestRelaunchRecommended
        case identityOrResetMismatch
    }

    enum Tone: Equatable, Sendable {
        case positive
        case warning
        case accent
        case secondary
    }

    enum RelaunchEmphasis: Equatable, Sendable {
        case primary
        case secondary
    }

    struct GuidancePresentation: Equatable, Sendable {
        let state: State
        let summaryText: String
        let summaryTone: Tone
        let guidanceText: String
        let guidanceTone: Tone
        let relaunchEmphasis: RelaunchEmphasis
        let relaunchTitle: String
        let troubleshootingBlocks: [String]
        /// Permissions the reset button clears. Empty hides the button.
        let resetKinds: Set<PermissionKind>
        /// The button waits inside the troubleshooting disclosure where a plain Request is still
        /// the right first step, so a new user is not steered to a reset.
        let resetRequiresDisclosure: Bool
    }

    /// Only denied permissions are reset, so working grants survive. The exception is a tap that
    /// failed although both of its grants read as allowed: those two records are the suspects.
    /// Microphone and Speech Recognition are never included, because macOS may terminate a running
    /// app when it revokes them.
    static func resetKinds(for state: State, snapshot: PermissionSnapshot) -> Set<PermissionKind> {
        switch state {
        case .fullyCapable, .degradedInject:
            return []
        case .tapCreateFailed:
            return [.inputMonitoring, .accessibility]
        case .skippedInputMonitoring, .missingCapabilities, .postRequestRelaunchRecommended,
             .identityOrResetMismatch:
            return deniedCoreKinds(in: snapshot)
        }
    }

    static func deniedCoreKinds(in snapshot: PermissionSnapshot) -> Set<PermissionKind> {
        var kinds: Set<PermissionKind> = []
        if !snapshot.canUseAX { kinds.insert(.accessibility) }
        if !snapshot.canListenTap { kinds.insert(.inputMonitoring) }
        if !snapshot.canPostEvents { kinds.insert(.postEvent) }
        return kinds
    }

    /// Resolves the mutually exclusive recovery state from capability, relaunch, and identity flags.
    static func resolveState(
        snapshot: PermissionSnapshot,
        status: PermissionCoordinator.Status,
        identityChanged: Bool,
        accessibilityReset: Bool,
        onboardingPosture: OnboardingPosture? = nil
    ) -> State {
        _ = onboardingPosture
        if snapshot.canListenTap && status.tapRunning && snapshot.isFullyCapable {
            return .fullyCapable
        }
        if snapshot.canListenTap && status.tapRunning && snapshot.isDegradedInject {
            return .degradedInject
        }
        if snapshot.canListenTap && snapshot.canUseAX && !status.tapRunning {
            return .tapCreateFailed
        }
        if identityChanged || accessibilityReset {
            return .identityOrResetMismatch
        }
        if status.recommendsRelaunchForAX {
            return .postRequestRelaunchRecommended
        }
        if snapshot.canUseAX && !snapshot.canListenTap {
            return .skippedInputMonitoring
        }
        return .missingCapabilities
    }

    /// Resolves full Permission Recovery presentation copy, semantic tones, relaunch emphasis, and
    /// collapsed troubleshooting blocks without referencing any AppKit views.
    static func resolve(
        snapshot: PermissionSnapshot,
        status: PermissionCoordinator.Status,
        engineLabel: String,
        bundleID: String,
        appPath: String,
        executablePath: String,
        cdHash: String?,
        identityChanged: Bool,
        accessibilityReset: Bool,
        siblingPaths: [String],
        onboardingPosture: OnboardingPosture? = nil,
        refusalKindResolver: (String) -> InjectRefusalKind = {
            PermissionCoordinator.refusalKind($0, path: nil)
        },
        loc: LocalizationManager = .shared
    ) -> GuidancePresentation {
        let permissionCopy = PermissionCopy.localized(using: loc)
        let state = resolveState(
            snapshot: snapshot,
            status: status,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            onboardingPosture: onboardingPosture
        )
        let tapWord = status.tapRunning ? loc.s("recovery.tap.running") : loc.s("recovery.tap.notRunning")

        var summaryText: String
        var summaryTone: Tone
        var guidanceText: String
        var guidanceTone: Tone
        let relaunchEmphasis: RelaunchEmphasis
        let troubleshootingBlocks: [String]

        switch state {
        case .fullyCapable:
            summaryText = loc.s("recovery.summary.allGood", engineLabel)
            summaryTone = .positive
            guidanceText = loc.s("recovery.guidance.allGood", bundleID)
            guidanceTone = .positive
            relaunchEmphasis = .secondary
            troubleshootingBlocks = []

        case .degradedInject:
            summaryText = loc.s("recovery.summary.degraded", engineLabel)
            summaryTone = .warning
            guidanceText = permissionCopy.degradedInjectTooltip(snapshot: snapshot)
            guidanceTone = .warning
            relaunchEmphasis = .secondary
            troubleshootingBlocks = []

        case .tapCreateFailed:
            summaryText = loc.s("recovery.summary.tapCreateFailed", engineLabel)
            summaryTone = .warning
            guidanceText = permissionCopy.tapCreateFailedDespiteListenGuidance
            guidanceTone = .warning
            relaunchEmphasis = .secondary
            troubleshootingBlocks = []

        case .identityOrResetMismatch:
            summaryText = missingSummary(
                snapshot: snapshot,
                tapWord: tapWord,
                engineLabel: engineLabel,
                accessibilityReset: accessibilityReset,
                identityChanged: identityChanged,
                permissionCopy: permissionCopy,
                loc: loc
            )
            summaryTone = .accent
            guidanceText = permissionCopy.binaryChangedGuidance(
                appPath: appPath,
                cdHash: cdHash
            )
            guidanceTone = .warning
            relaunchEmphasis = .primary
            troubleshootingBlocks = []

        case .postRequestRelaunchRecommended:
            summaryText = missingSummary(
                snapshot: snapshot,
                tapWord: tapWord,
                engineLabel: engineLabel,
                accessibilityReset: false,
                identityChanged: false,
                permissionCopy: permissionCopy,
                loc: loc
            )
            summaryTone = .accent
            guidanceText = permissionCopy.relaunchAfterSettingsGuidance(
                missingNames: permissionCopy.missingCapabilityNames(snapshot)
            )
            guidanceTone = .warning
            relaunchEmphasis = .primary
            troubleshootingBlocks = nonAnomalyTroubleshootingBlocks(
                executablePath: executablePath,
                cdHash: cdHash,
                permissionCopy: permissionCopy
            )

        case .skippedInputMonitoring:
            summaryText = loc.s("recovery.summary.skippedInputMonitoring", engineLabel)
            summaryTone = .accent
            guidanceText = loc.s("recovery.guidance.skippedInputMonitoring")
            guidanceTone = .secondary
            relaunchEmphasis = .secondary
            troubleshootingBlocks = nonAnomalyTroubleshootingBlocks(
                executablePath: executablePath,
                cdHash: cdHash,
                permissionCopy: permissionCopy
            )

        case .missingCapabilities:
            summaryText = missingSummary(
                snapshot: snapshot,
                tapWord: tapWord,
                engineLabel: engineLabel,
                accessibilityReset: false,
                identityChanged: false,
                permissionCopy: permissionCopy,
                loc: loc
            )
            summaryTone = .accent
            guidanceText = loc.s("recovery.guidance.finishGranting")
            guidanceTone = .secondary
            relaunchEmphasis = .secondary
            troubleshootingBlocks = nonAnomalyTroubleshootingBlocks(
                executablePath: executablePath,
                cdHash: cdHash,
                permissionCopy: permissionCopy
            )
        }

        if !siblingPaths.isEmpty {
            guidanceText += "\n" + loc.s(
                "recovery.guidance.siblings",
                ProcessIdentity.preferredInstalledAppPath
            )
            guidanceTone = .warning
        }

        // Failed inject outcomes bump urgency (not a quiet Active).
        if let outcome = status.lastInjectOutcome {
            switch outcome {
            case .succeeded, .degradedAXOnly:
                break
            case .postedUnverified:
                // Informational only — Cmd+V was sent, but AX can't confirm (normal for Chrome,
                // Electron, and apps that hide accessibility values). Do not override summary color.
                guidanceText = loc.s("recovery.inject.postedUnverified")
            case .refused(let reason):
                summaryTone = .accent
                if snapshot.canListenTap && status.tapRunning {
                    summaryText = loc.s("recovery.inject.refusedSummary", engineLabel)
                    guidanceText = guidanceForInjectRefuse(
                        kind: refusalKindResolver(reason),
                        reason: reason,
                        canUseAX: snapshot.canUseAX,
                        loc: loc
                    )
                    guidanceTone = .warning
                }
            case .failedSilent:
                summaryText = loc.s(
                    "recovery.inject.failedSummary",
                    tapWord,
                    engineLabel
                )
                summaryTone = .accent
                guidanceText = loc.s("recovery.inject.failedGuidance")
                guidanceTone = .warning
            }
        }

        let relaunchTitle = relaunchEmphasis == .primary
            ? loc.s("recovery.relaunchRecommended")
            : loc.s("recovery.relaunch")

        return GuidancePresentation(
            state: state,
            summaryText: summaryText,
            summaryTone: summaryTone,
            guidanceText: guidanceText,
            guidanceTone: guidanceTone,
            relaunchEmphasis: relaunchEmphasis,
            relaunchTitle: relaunchTitle,
            troubleshootingBlocks: troubleshootingBlocks,
            resetKinds: resetKinds(for: state, snapshot: snapshot),
            resetRequiresDisclosure: state == .missingCapabilities || state == .skippedInputMonitoring
        )
    }

    static func guidanceForInjectRefuse(
        kind: InjectRefusalKind,
        reason: String,
        canUseAX: Bool,
        loc: LocalizationManager = .shared
    ) -> String {
        // A missing Accessibility grant outranks whichever branch refused: nothing else can be
        // acted on until it is restored.
        guard canUseAX else { return loc.s("recovery.refuse.ax", reason) }
        return kind.guidanceTakesReason
            ? loc.s(kind.guidanceKey, reason)
            : loc.s(kind.guidanceKey)
    }

    private static func missingSummary(
        snapshot: PermissionSnapshot,
        tapWord: String,
        engineLabel: String,
        accessibilityReset: Bool,
        identityChanged: Bool,
        permissionCopy: PermissionCopy.Localized,
        loc: LocalizationManager
    ) -> String {
        var summary = loc.s(
            "recovery.summary.missing",
            permissionCopy.missingCapabilitiesSummary(snapshot),
            tapWord,
            engineLabel
        )
        if snapshot.blocksDefaultEventTap {
            summary += loc.s("recovery.suffix.listenAXRequired")
        }
        if accessibilityReset {
            summary += loc.s("recovery.suffix.axReset")
        }
        if identityChanged {
            summary += loc.s("recovery.suffix.identityChanged")
        }
        return summary
    }

    private static func nonAnomalyTroubleshootingBlocks(
        executablePath: String,
        cdHash: String?,
        permissionCopy: PermissionCopy.Localized
    ) -> [String] {
        [
            permissionCopy.settingsToggleMismatchGuidance(
                executablePath: executablePath,
                cdHash: cdHash
            ),
            permissionCopy.staleLegacyBundleIdGuidance,
            permissionCopy.staleTCCRecordGuidance
        ]
    }
}
