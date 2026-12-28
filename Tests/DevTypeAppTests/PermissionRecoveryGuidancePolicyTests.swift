import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class PermissionRecoveryGuidancePolicyTests: XCTestCase {
    private let appPath = "/Applications/DevType.app"
    private let executablePath = "/Applications/DevType.app/Contents/MacOS/DevType"
    private let cdHash = "abcdef0123456789"

    private func makeLocalization(_ language: AppLanguage = .en) -> LocalizationManager {
        let loc = LocalizationManager()
        loc.language = language
        return loc
    }

    private func resolve(
        snapshot: PermissionSnapshot,
        tapRunning: Bool = false,
        recommendsRelaunchForAX: Bool = false,
        lastInjectOutcome: PermissionCoordinator.InjectOutcome? = nil,
        identityChanged: Bool = false,
        accessibilityReset: Bool = false,
        siblingPaths: [String] = [],
        onboardingPosture: OnboardingPosture? = nil,
        secureInputLabel: String? = nil,
        isEngineEnabled: Bool = true,
        refusalKindResolver: @escaping (String) -> InjectRefusalKind = {
            PermissionCoordinator.refusalKind($0, path: nil)
        },
        loc: LocalizationManager? = nil
    ) -> PermissionRecoveryGuidancePolicy.GuidancePresentation {
        let status = PermissionCoordinator.Status(
            snapshot: snapshot,
            tapRunning: tapRunning,
            recommendsRelaunchForAX: recommendsRelaunchForAX,
            lastInjectOutcome: lastInjectOutcome
        )
        return PermissionRecoveryGuidancePolicy.resolve(
            snapshot: snapshot,
            status: status,
            secureInputLabel: secureInputLabel,
            isEngineEnabled: isEngineEnabled,
            appPath: appPath,
            executablePath: executablePath,
            cdHash: cdHash,
            identityChanged: identityChanged,
            accessibilityReset: accessibilityReset,
            siblingPaths: siblingPaths,
            onboardingPosture: onboardingPosture,
            refusalKindResolver: refusalKindResolver,
            loc: loc ?? makeLocalization()
        )
    }

    // MARK: - Reset button

    func testResetCoversOnlyDeniedPermissionsAndNeverVoice() {
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        for state in PermissionRecoveryGuidancePolicy.State.allCases {
            let kinds = PermissionRecoveryGuidancePolicy.resetKinds(for: state, snapshot: snapshot)
            switch state {
            case .fullyCapable, .degradedInject, .paused:
                XCTAssertTrue(kinds.isEmpty, "\(state)")
            case .tapCreateFailed:
                XCTAssertEqual(kinds, [.inputMonitoring, .accessibility], "\(state)")
            case .skippedInputMonitoring, .missingCapabilities, .postRequestRelaunchRecommended,
                 .identityOrResetMismatch:
                XCTAssertEqual(kinds, [.inputMonitoring, .postEvent], "\(state)")
            }
        }
    }

    func testResetWaitsInTheDisclosureWhileARequestIsTheRightFirstStep() {
        let missing = resolve(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        )
        XCTAssertEqual(missing.state, .missingCapabilities)
        XCTAssertTrue(missing.resetRequiresDisclosure)
        XCTAssertEqual(missing.resetKinds, [.accessibility, .inputMonitoring, .postEvent])

        let changed = resolve(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: true),
            identityChanged: true
        )
        XCTAssertEqual(changed.state, .identityOrResetMismatch)
        XCTAssertFalse(changed.resetRequiresDisclosure)
        XCTAssertEqual(changed.resetKinds, [.accessibility, .inputMonitoring])
    }

    // MARK: - Table-driven state machine coverage

    func testTableDrivenStateTransitionsCoverEveryMutuallyExclusiveState() {
        struct Case {
            let name: String
            let snapshot: PermissionSnapshot
            let tapRunning: Bool
            let recommendsRelaunch: Bool
            let identityChanged: Bool
            let accessibilityReset: Bool
            let onboardingPosture: OnboardingPosture?
            var isEngineEnabled = true
            let expectedState: PermissionRecoveryGuidancePolicy.State
            let expectedRelaunch: PermissionRecoveryGuidancePolicy.RelaunchEmphasis
        }

        let cases: [Case] = [
            Case(
                name: "fullyCapable when all grants active and tap running",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
                tapRunning: true,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                expectedState: .fullyCapable,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "degradedInject when Listen and AX active with tap running but Post Events missing",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false),
                tapRunning: true,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                expectedState: .degradedInject,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "tapCreateFailed when Listen and AX granted but tap not running",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                expectedState: .tapCreateFailed,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "paused when Listen and AX granted but the user paused expansion",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                isEngineEnabled: false,
                expectedState: .paused,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "a missing permission outranks paused",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                isEngineEnabled: false,
                expectedState: .missingCapabilities,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "skippedInputMonitoring when AX granted and Input Monitoring missing in ax-only mode",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedAccessibilityOnly,
                expectedState: .skippedInputMonitoring,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "skippedInputMonitoring when AX granted and Input Monitoring missing with nil posture",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: nil,
                expectedState: .skippedInputMonitoring,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "missingCapabilities when all capabilities missing without relaunch or identity anomaly",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .deferred,
                expectedState: .missingCapabilities,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "missingCapabilities when only Accessibility missing without relaunch or identity anomaly",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .notStarted,
                expectedState: .missingCapabilities,
                expectedRelaunch: .secondary
            ),
            Case(
                name: "postRequestRelaunchRecommended promotes Relaunch when recommendsRelaunchForAX is true",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: true,
                identityChanged: false,
                accessibilityReset: false,
                onboardingPosture: .completedAccessibilityOnly,
                expectedState: .postRequestRelaunchRecommended,
                expectedRelaunch: .primary
            ),
            Case(
                name: "identityOrResetMismatch when identityChanged is true",
                snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
                tapRunning: false,
                recommendsRelaunch: false,
                identityChanged: true,
                accessibilityReset: false,
                onboardingPosture: .completedFull,
                expectedState: .identityOrResetMismatch,
                expectedRelaunch: .primary
            ),
            Case(
                name: "identityOrResetMismatch outranks postRequestRelaunchRecommended when accessibilityReset is true",
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true),
                tapRunning: false,
                recommendsRelaunch: true,
                identityChanged: false,
                accessibilityReset: true,
                onboardingPosture: .completedFull,
                expectedState: .identityOrResetMismatch,
                expectedRelaunch: .primary
            )
        ]

        var coveredStates = Set<PermissionRecoveryGuidancePolicy.State>()
        let loc = makeLocalization()

        for row in cases {
            let presentation = resolve(
                snapshot: row.snapshot,
                tapRunning: row.tapRunning,
                recommendsRelaunchForAX: row.recommendsRelaunch,
                identityChanged: row.identityChanged,
                accessibilityReset: row.accessibilityReset,
                onboardingPosture: row.onboardingPosture,
                isEngineEnabled: row.isEngineEnabled,
                loc: loc
            )
            coveredStates.insert(presentation.state)
            XCTAssertEqual(presentation.state, row.expectedState, row.name)
            XCTAssertEqual(presentation.relaunchEmphasis, row.expectedRelaunch, row.name)
            let expectedTitle = row.expectedRelaunch == .primary
                ? loc.s("recovery.relaunchRecommended")
                : loc.s("recovery.relaunch")
            XCTAssertEqual(presentation.relaunchTitle, expectedTitle, row.name)
        }

        XCTAssertEqual(
            coveredStates,
            Set(PermissionRecoveryGuidancePolicy.State.allCases),
            "Every PermissionRecoveryGuidancePolicy.State case must be covered"
        )
    }

    // MARK: - Per-state copy, tone, and disclosure contracts

    func testFullyCapablePresentation() {
        let loc = makeLocalization()
        let presentation = resolve(
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: true,
            loc: loc
        )

        XCTAssertEqual(presentation.state, .fullyCapable)
        XCTAssertEqual(presentation.summaryText, loc.s("recovery.summary.allGood"))
        XCTAssertEqual(presentation.summaryTone, .positive)
        XCTAssertEqual(presentation.guidanceText, loc.s("recovery.guidance.allGood"))
        XCTAssertEqual(presentation.guidanceTone, .positive)
        XCTAssertEqual(presentation.relaunchEmphasis, .secondary)
        XCTAssertTrue(presentation.troubleshootingBlocks.isEmpty)
    }

    func testDegradedInjectPresentation() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let presentation = resolve(snapshot: snapshot, tapRunning: true, loc: loc)

        XCTAssertEqual(presentation.state, .degradedInject)
        XCTAssertEqual(presentation.summaryText, loc.s("recovery.summary.degraded"))
        XCTAssertEqual(presentation.summaryTone, .warning)
        XCTAssertEqual(presentation.guidanceText, permissionCopy.degradedInjectTooltip(snapshot: snapshot))
        XCTAssertEqual(presentation.guidanceTone, .warning)
        XCTAssertEqual(presentation.relaunchEmphasis, .secondary)
        XCTAssertTrue(presentation.troubleshootingBlocks.isEmpty)
    }

    func testSecureInputIsNotHiddenBehindAReadySummary() {
        let loc = makeLocalization()
        let presentation = resolve(
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: true,
            secureInputLabel: "Secure Input",
            loc: loc
        )
        XCTAssertEqual(presentation.summaryText, loc.s("recovery.summary.allGood") + " · Secure Input")
    }

    func testPausedPresentationPointsAtResumeAndNeverAtPermissions() {
        for language in AppLanguage.concreteCases {
            let loc = makeLocalization(language)
            let full = resolve(
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
                // An old failure must not push Resume out of the guidance.
                lastInjectOutcome: .failedSilent,
                isEngineEnabled: false,
                loc: loc
            )
            XCTAssertEqual(full.state, .paused)
            XCTAssertEqual(full.summaryText, loc.s("recovery.summary.paused"))
            XCTAssertEqual(full.guidanceText, loc.s("recovery.guidance.paused"))
            XCTAssertTrue(full.guidanceText.contains(loc.s("home.action.resume")), language.rawValue)
            XCTAssertEqual(full.summaryTone, .secondary)
            XCTAssertEqual(full.relaunchEmphasis, .secondary)
            XCTAssertTrue(full.resetKinds.isEmpty)
            XCTAssertTrue(full.troubleshootingBlocks.isEmpty)

            let withoutPostEvents = resolve(
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false),
                isEngineEnabled: false,
                loc: loc
            )
            XCTAssertEqual(withoutPostEvents.state, .paused)
            XCTAssertTrue(withoutPostEvents.guidanceText.contains(loc.s("recovery.cap.postEvents")))
        }
    }

    func testTapCreateFailedPresentation() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let presentation = resolve(
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: false,
            loc: loc
        )

        XCTAssertEqual(presentation.state, .tapCreateFailed)
        XCTAssertEqual(presentation.summaryText, loc.s("recovery.summary.tapCreateFailed"))
        XCTAssertEqual(presentation.summaryTone, .warning)
        XCTAssertEqual(presentation.guidanceText, permissionCopy.tapCreateFailedDespiteListenGuidance)
        XCTAssertEqual(presentation.guidanceTone, .warning)
        XCTAssertEqual(presentation.relaunchEmphasis, .secondary)
        XCTAssertTrue(presentation.troubleshootingBlocks.isEmpty)
    }

    func testSkippedInputMonitoringKeepsRelaunchSecondaryAndHidesMismatchDiagnosticsInDisclosure() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let presentation = resolve(
            snapshot: snapshot,
            onboardingPosture: .completedAccessibilityOnly,
            loc: loc
        )

        XCTAssertEqual(presentation.state, .skippedInputMonitoring)
        XCTAssertEqual(
            presentation.summaryText,
            loc.s("recovery.summary.skippedInputMonitoring")
        )
        XCTAssertEqual(presentation.summaryTone, .accent)
        XCTAssertEqual(presentation.guidanceText, loc.s("recovery.guidance.skippedInputMonitoring"))
        XCTAssertEqual(presentation.guidanceTone, .secondary)
        XCTAssertEqual(presentation.relaunchEmphasis, .secondary)
        XCTAssertEqual(presentation.relaunchTitle, loc.s("recovery.relaunch"))
        XCTAssertFalse(presentation.guidanceText.contains(executablePath))
        XCTAssertFalse(presentation.guidanceText.contains("Scripts/reset-tcc.sh"))
        XCTAssertEqual(
            presentation.troubleshootingBlocks,
            [
                permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: executablePath,
                    cdHash: cdHash
                ),
                permissionCopy.staleLegacyBundleIdGuidance,
                permissionCopy.staleTCCRecordGuidance
            ]
        )
    }

    func testMissingCapabilitiesUsesNeutralFinishGrantingAndCollapsedTroubleshooting() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let presentation = resolve(snapshot: snapshot, loc: loc)

        XCTAssertEqual(presentation.state, .missingCapabilities)
        XCTAssertEqual(presentation.summaryTone, .accent)
        XCTAssertEqual(
            presentation.summaryText,
            loc.s("recovery.summary.missing", permissionCopy.missingRequiredNames(snapshot))
        )
        XCTAssertFalse(
            presentation.summaryText.contains(loc.s("recovery.cap.postEvents")),
            "Text expansion does not wait for Post Events"
        )
        XCTAssertEqual(presentation.guidanceText, loc.s("recovery.guidance.finishGranting"))
        XCTAssertEqual(presentation.guidanceTone, .secondary)
        XCTAssertEqual(presentation.relaunchEmphasis, .secondary)
        XCTAssertEqual(presentation.relaunchTitle, loc.s("recovery.relaunch"))
        XCTAssertFalse(presentation.guidanceText.contains(executablePath))
        XCTAssertFalse(presentation.guidanceText.contains("Scripts/reset-tcc.sh"))
        XCTAssertEqual(
            presentation.troubleshootingBlocks,
            [
                permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: executablePath,
                    cdHash: cdHash
                ),
                permissionCopy.staleLegacyBundleIdGuidance,
                permissionCopy.staleTCCRecordGuidance
            ]
        )
    }

    func testPostRequestRelaunchRecommendedPromotesRelaunchAndKeepsRawPathsInDisclosure() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let presentation = resolve(
            snapshot: snapshot,
            recommendsRelaunchForAX: true,
            loc: loc
        )

        XCTAssertEqual(presentation.state, .postRequestRelaunchRecommended)
        XCTAssertEqual(presentation.summaryTone, .accent)
        XCTAssertEqual(
            presentation.guidanceText,
            permissionCopy.relaunchAfterSettingsGuidance(
                missingNames: permissionCopy.missingCapabilityNames(snapshot)
            )
        )
        XCTAssertTrue(presentation.guidanceText.contains(loc.s("recovery.cap.inputMonitoring")))
        XCTAssertEqual(presentation.guidanceTone, .warning)
        XCTAssertEqual(presentation.relaunchEmphasis, .primary)
        XCTAssertEqual(presentation.relaunchTitle, loc.s("recovery.relaunchRecommended"))
        XCTAssertFalse(presentation.guidanceText.contains(executablePath))
        XCTAssertFalse(presentation.guidanceText.contains("Scripts/reset-tcc.sh"))
        XCTAssertEqual(
            presentation.troubleshootingBlocks,
            [
                permissionCopy.settingsToggleMismatchGuidance(
                    executablePath: executablePath,
                    cdHash: cdHash
                ),
                permissionCopy.staleLegacyBundleIdGuidance,
                permissionCopy.staleTCCRecordGuidance
            ]
        )
    }

    func testIdentityOrResetMismatchSurfacesBinaryChangedGuidanceInlineAndPromotesRelaunch() {
        let loc = makeLocalization()
        let permissionCopy = PermissionCopy.localized(using: loc)
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let presentation = resolve(
            snapshot: snapshot,
            identityChanged: true,
            accessibilityReset: true,
            loc: loc
        )

        XCTAssertEqual(presentation.state, .identityOrResetMismatch)
        XCTAssertTrue(presentation.summaryText.contains(loc.s("recovery.suffix.axReset")))
        XCTAssertTrue(presentation.summaryText.contains(loc.s("recovery.suffix.identityChanged")))
        XCTAssertEqual(
            presentation.guidanceText,
            permissionCopy.binaryChangedGuidance(appPath: appPath, cdHash: nil)
        )
        XCTAssertEqual(presentation.guidanceTone, .warning)
        XCTAssertEqual(presentation.relaunchEmphasis, .primary)
        XCTAssertEqual(presentation.relaunchTitle, loc.s("recovery.relaunchRecommended"))
        XCTAssertTrue(presentation.troubleshootingBlocks.isEmpty)
    }

    // MARK: - Sibling paths overrides

    func testSiblingPathsOverrideAppendsInlineSiblingWarningAndElevatesGuidanceTone() {
        let loc = makeLocalization()
        let siblings = ["/Users/dev/DevType/.build/DevType.app"]
        let expectedLine = loc.s("recovery.guidance.siblings", ProcessIdentity.preferredInstalledAppPath)

        let missing = resolve(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
            siblingPaths: siblings,
            loc: loc
        )
        XCTAssertEqual(missing.state, .missingCapabilities)
        XCTAssertEqual(
            missing.guidanceText,
            loc.s("recovery.guidance.finishGranting") + "\n" + expectedLine
        )
        XCTAssertEqual(missing.guidanceTone, .warning)

        let identity = resolve(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
            identityChanged: true,
            siblingPaths: siblings,
            loc: loc
        )
        XCTAssertEqual(identity.state, .identityOrResetMismatch)
        XCTAssertTrue(identity.guidanceText.hasSuffix("\n" + expectedLine))
        XCTAssertEqual(identity.guidanceTone, .warning)
    }

    // MARK: - Inject outcome overrides

    func testLastInjectOutcomeOverridesPreserveRefusalAndSilentFailureReporting() {
        let loc = makeLocalization()
        let fullSnapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        // Succeeded and degradedAXOnly leave the baseline presentation intact.
        for benign in [PermissionCoordinator.InjectOutcome.succeeded, .degradedAXOnly] {
            let presentation = resolve(
                snapshot: fullSnapshot,
                tapRunning: true,
                lastInjectOutcome: benign,
                loc: loc
            )
            XCTAssertEqual(presentation.summaryText, loc.s("recovery.summary.allGood"))
            XCTAssertEqual(presentation.summaryTone, .positive)
            XCTAssertEqual(presentation.guidanceText, loc.s("recovery.guidance.allGood"))
            XCTAssertEqual(presentation.guidanceTone, .positive)
        }

        // postedUnverified updates guidance without changing summaryTone.
        let unverified = resolve(
            snapshot: fullSnapshot,
            tapRunning: true,
            lastInjectOutcome: .postedUnverified,
            loc: loc
        )
        XCTAssertEqual(unverified.summaryTone, .positive)
        XCTAssertEqual(unverified.guidanceText, loc.s("recovery.inject.postedUnverified"))

        // refused with active tap overrides summary and guidance using the refusal kind remedy.
        let refusedTapRunning = resolve(
            snapshot: fullSnapshot,
            tapRunning: true,
            lastInjectOutcome: .refused("Post Events required"),
            refusalKindResolver: { _ in .postEventsRequired },
            loc: loc
        )
        XCTAssertEqual(refusedTapRunning.summaryText, loc.s("recovery.inject.refusedSummary"))
        XCTAssertEqual(refusedTapRunning.summaryTone, .accent)
        XCTAssertEqual(refusedTapRunning.guidanceText, loc.s("recovery.refuse.postEvents"))
        XCTAssertEqual(refusedTapRunning.guidanceTone, .warning)

        // refused while tap is not running elevates summary tone but preserves missing guidance.
        let refusedTapStopped = resolve(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
            tapRunning: false,
            lastInjectOutcome: .refused("Accessibility unavailable"),
            refusalKindResolver: { _ in .accessibilityUnavailable },
            loc: loc
        )
        XCTAssertEqual(refusedTapStopped.summaryTone, .accent)
        XCTAssertEqual(refusedTapStopped.guidanceText, loc.s("recovery.guidance.finishGranting"))

        // failedSilent overrides both summary and guidance.
        let failedSilent = resolve(
            snapshot: fullSnapshot,
            tapRunning: true,
            lastInjectOutcome: .failedSilent,
            loc: loc
        )
        XCTAssertEqual(
            failedSilent.summaryText,
            loc.s("recovery.inject.failedSummary")
        )
        XCTAssertEqual(failedSilent.summaryTone, .accent)
        XCTAssertEqual(failedSilent.guidanceText, loc.s("recovery.inject.failedGuidance"))
        XCTAssertEqual(failedSilent.guidanceTone, .warning)
    }

    // MARK: - Localization parity for skippedInputMonitoring

    func testSkippedInputMonitoringCopyResolvesInEverySupportedLanguage() {
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        for language in AppLanguage.concreteCases {
            let loc = makeLocalization(language)
            let presentation = resolve(
                snapshot: snapshot,
                onboardingPosture: .completedAccessibilityOnly,
                loc: loc
            )
            XCTAssertNotEqual(
                presentation.summaryText,
                "recovery.summary.skippedInputMonitoring",
                "[\(language.rawValue)] skippedInputMonitoring summary key did not resolve"
            )
            XCTAssertNotEqual(
                presentation.guidanceText,
                "recovery.guidance.skippedInputMonitoring",
                "[\(language.rawValue)] skippedInputMonitoring guidance key did not resolve"
            )
            XCTAssertFalse(presentation.summaryText.isEmpty)
            XCTAssertFalse(presentation.guidanceText.isEmpty)
        }
    }
}
