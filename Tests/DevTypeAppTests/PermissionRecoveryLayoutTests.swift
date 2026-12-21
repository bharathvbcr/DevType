import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

/// Regression coverage for permission UI defects that are otherwise only visible after the
/// window has shipped. These checks intentionally exercise DevType's real minimum/default size.
final class PermissionRecoveryLayoutTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testPermissionRecoveryLabelsFitAtDefaultWindowSize() {
        _ = NSApplication.shared
        let controller = PermissionRecoveryController()
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        PermissionRecoveryWindowLayout.apply(to: window)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let visibleLabels = descendants(of: controller.view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && !$0.stringValue.isEmpty && !$0.isEditable }

        XCTAssertFalse(visibleLabels.isEmpty)
        for label in visibleLabels where label.cell?.wraps == true {
            let width = max(1, label.bounds.width)
            let required = ceil(label.attributedStringValue.boundingRect(
                with: NSSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height)
            // AppKit's field cell adds roughly one line of internal leading to this estimate.
            // Allow that decoration, but never an entire additional wrapped content line.
            let cellDecoration = (label.font?.pointSize ?? 11) + 4
            XCTAssertGreaterThanOrEqual(
                label.bounds.height + cellDecoration,
                required,
                "Permission guidance is clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
            )
        }
    }

    func testPermissionRequestButtonsAreVisiblyDisabledDuringSettle() {
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: false,
                requestInFlight: false
            ),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: true)
        )
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: false,
                requestInFlight: true
            ),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: false)
        )
        XCTAssertEqual(
            PermissionRequestButtonPresentation.resolve(
                isGranted: true,
                requestInFlight: false
            ),
            PermissionRequestButtonPresentation(isGranted: true, isEnabled: false)
        )
    }

    func testPermissionRecoveryWindowCannotResizeBelowUsableContentBounds() {
        _ = NSApplication.shared
        let window = NSWindow()

        PermissionRecoveryWindowLayout.apply(to: window)

        XCTAssertEqual(window.contentMinSize, NSSize(width: 560, height: 520))
        XCTAssertEqual(window.contentView?.frame.size, NSSize(width: 640, height: 720))
    }

    func testRecoveryWindowOwnsPersistentTapFailureWithoutStackingAModalAlert() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        let alertBody = try SourceTree.functionBody("func presentTapFailedAlert()", in: delegate)

        XCTAssertTrue(delegate.contains("var isPermissionRecoveryVisible: Bool"))
        XCTAssertTrue(alertBody.contains("isOnboardingVisible || isPermissionRecoveryVisible"))
    }

    /// A misspelled or unavailable SF Symbol becomes a blank badge with no visible fallback.
    /// Scan every direct `symbol:` literal in the app-core UI so the whole class of defect stays
    /// fixed rather than pinning the test to the one spelling that exposed it.
    func testEveryDirectUISymbolLiteralRenders() throws {
        let sourceRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        let regex = try NSRegularExpression(pattern: #"\bsymbol:\s*\"([^\"]+)\""#)

        var checked = Set<String>()
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in regex.matches(in: source, range: range) {
                guard let capture = Range(match.range(at: 1), in: source) else { continue }
                checked.insert(String(source[capture]))
            }
        }

        XCTAssertFalse(checked.isEmpty)
        for symbol in checked.sorted() {
            XCTAssertNotNil(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                "UI symbol does not render on the deployment system: \(symbol)"
            )
        }
    }

    @MainActor
    func testCoordinatorStatusUpdatesVisibleRecoveryWithoutReprobing() {
        _ = NSApplication.shared
        let missingSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let missingStatus = PermissionCoordinator.Status(
            snapshot: missingSnapshot,
            tapRunning: false,
            recommendsRelaunchForAX: true
        )
        var refreshCalls = 0
        var snapshotCalls = 0
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: {
                snapshotCalls += 1
                return missingSnapshot
            },
            refreshCoordinatorStatus: { _ in
                refreshCalls += 1
                return missingStatus
            },
            latestCoordinatorStatusProvider: { missingStatus },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: true
                )
            }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }

        let delegate = AppDelegate()
        delegate.permissionWindowController = NSWindowController(window: window)
        XCTAssertTrue(delegate.isPermissionRecoveryVisible)

        // Reset counters after initial loadView/viewDidAppear.
        refreshCalls = 0
        snapshotCalls = 0

        let grantedSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: true,
            canPostEvents: true
        )
        let grantedStatus = PermissionCoordinator.Status(
            snapshot: grantedSnapshot,
            tapRunning: true,
            recommendsRelaunchForAX: false
        )

        delegate.handleCoordinatorStatus(grantedStatus)

        let loc = LocalizationManager.shared
        XCTAssertEqual(refreshCalls, 0, "handleCoordinatorStatus must not call refreshCoordinatorStatus")
        XCTAssertEqual(snapshotCalls, 0, "handleCoordinatorStatus must not run PermissionProbe().snapshot()")
        XCTAssertEqual(controller.accessibilityStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.inputMonitoringStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.postEventStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.accessibilityRequestButtonForTesting?.isEnabled, false)
        XCTAssertEqual(controller.inputMonitoringRequestButtonForTesting?.isEnabled, false)
        XCTAssertEqual(controller.postEventRequestButtonForTesting?.isEnabled, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunch"))
        XCTAssertTrue(
            controller.summaryTextForTesting.contains(
                EngineDisplayPresentation.statusName(for: .active, urgentInject: false, loc: loc)
            )
        )
        XCTAssertEqual(
            controller.lastDiagnosticsEvidenceForTesting?.injectHealth,
            loc.s("recovery.health.full")
        )
    }

    @MainActor
    func testApplyCoordinatorStatusDeduplicatesUnchangedSignature() {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let axKey = ProcessIdentity.accessibilityGrantedCDHashDefaultsKey
        let previousGrantedHash = defaults.object(forKey: axKey)
        defaults.removeObject(forKey: axKey)
        defer {
            if let previousGrantedHash {
                defaults.set(previousGrantedHash, forKey: axKey)
            } else {
                defaults.removeObject(forKey: axKey)
            }
        }
        let initialStatus = PermissionCoordinator.Status(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
            tapRunning: false,
            recommendsRelaunchForAX: false
        )
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { initialStatus.snapshot },
            siblingPathsProvider: { [] },
            refreshCoordinatorStatus: { _ in initialStatus },
            latestCoordinatorStatusProvider: { initialStatus },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: false
                )
            }
        )
        _ = controller.view

        let countAfterLoad = controller.renderCountForTesting
        XCTAssertGreaterThanOrEqual(countAfterLoad, 1)
        let loc = LocalizationManager.shared
        XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunch"))
        XCTAssertEqual(controller.guidanceTextForTesting, loc.s("recovery.guidance.finishGranting"))

        // Identical status delivery must stay a no-op.
        controller.applyCoordinatorStatus(initialStatus)
        XCTAssertEqual(controller.renderCountForTesting, countAfterLoad)

        // Changing relaunch recommendation must trigger a re-render and promote Relaunch.
        let relaunchStatus = PermissionCoordinator.Status(
            snapshot: initialStatus.snapshot,
            tapRunning: false,
            recommendsRelaunchForAX: true
        )
        controller.applyCoordinatorStatus(relaunchStatus)
        XCTAssertEqual(controller.renderCountForTesting, countAfterLoad + 1)
        XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.primary)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunchRecommended"))

        // Repeating the same relaunch status must be a no-op.
        controller.applyCoordinatorStatus(relaunchStatus)
        XCTAssertEqual(controller.renderCountForTesting, countAfterLoad + 1)

        // Changing requestInFlight must trigger a re-render.
        controller.setRequestInFlightForTesting(true)
        controller.applyCoordinatorStatus(relaunchStatus)
        XCTAssertEqual(controller.renderCountForTesting, countAfterLoad + 2)
    }

    @MainActor
    func testSettingsFallbackLabelClearsWhenTargetOrAllCapabilitiesGranted() {
        _ = NSApplication.shared
        let initialStatus = PermissionCoordinator.Status(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false),
            tapRunning: false,
            recommendsRelaunchForAX: false
        )
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { initialStatus.snapshot },
            refreshCoordinatorStatus: { _ in initialStatus },
            latestCoordinatorStatusProvider: { initialStatus },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: false
                )
            }
        )
        _ = controller.view

        // Show fallback guidance for Accessibility.
        controller.showSettingsFallbackForTesting(kind: .accessibility, text: "Open Accessibility settings")
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)

        // Granting an unrelated capability keeps the Accessibility fallback visible.
        controller.applyCoordinatorStatus(
            PermissionCoordinator.Status(
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false),
                tapRunning: false,
                recommendsRelaunchForAX: false
            )
        )
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertEqual(controller.settingsFallbackLabelForTesting.stringValue, "Open Accessibility settings")

        // Granting the targeted capability clears and hides settingsFallbackLabel.
        controller.applyCoordinatorStatus(
            PermissionCoordinator.Status(
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false),
                tapRunning: true,
                recommendsRelaunchForAX: false
            )
        )
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)

        // Generic fallback (no specific target) clears when all capabilities become granted.
        controller.showSettingsFallbackForTesting(kind: nil, text: "Grant remaining permissions")
        controller.applyCoordinatorStatus(
            PermissionCoordinator.Status(
                snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
                tapRunning: true,
                recommendsRelaunchForAX: false
            )
        )
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)
    }

    @MainActor
    func testDragCompanionGrantRefreshesRecoveryWithoutAppActivation() {
        _ = NSApplication.shared
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        var refreshAlertFlags: [Bool] = []
        let companion = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { companion.dismiss() }

        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { currentSnapshot },
            dragCompanion: companion,
            refreshCoordinatorStatus: { presentAlert in
                refreshAlertFlags.append(presentAlert)
                return PermissionCoordinator.Status(
                    snapshot: currentSnapshot,
                    tapRunning: !currentSnapshot.blocksDefaultEventTap,
                    recommendsRelaunchForAX: false
                )
            },
            latestCoordinatorStatusProvider: {
                PermissionCoordinator.Status(
                    snapshot: currentSnapshot,
                    tapRunning: !currentSnapshot.blocksDefaultEventTap,
                    recommendsRelaunchForAX: false
                )
            },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: true
                )
            }

        )
        _ = controller.view
        refreshAlertFlags.removeAll()

        controller.showSettingsFallbackForTesting(kind: .accessibility, text: "Drag DevType into Accessibility")
        companion.show(for: .accessibility)
        XCTAssertTrue(companion.isVisible)

        currentSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: true,
            canPostEvents: true
        )
        companion.pollPermissionsOnce()

        let loc = LocalizationManager.shared
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(refreshAlertFlags, [false])
        XCTAssertEqual(controller.accessibilityStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)
    }

    @MainActor
    func testApplicationDidBecomeActiveSkipsClosedRecoveryAndOnboardingWindows() {
        _ = NSApplication.shared
        let missingSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let missingStatus = PermissionCoordinator.Status(
            snapshot: missingSnapshot,
            tapRunning: false,
            recommendsRelaunchForAX: false
        )

        var recoveryRefreshCalls = 0
        var recoveryLatestStatusCalls = 0
        var recoverySnapshotCalls = 0
        let recoveryController = PermissionRecoveryController(
            permissionSnapshotProvider: {
                recoverySnapshotCalls += 1
                return missingSnapshot
            },
            refreshCoordinatorStatus: { _ in
                recoveryRefreshCalls += 1
                return missingStatus
            },
            latestCoordinatorStatusProvider: {
                recoveryLatestStatusCalls += 1
                return nil
            }
        )
        let recoveryWindow = NSWindow(contentViewController: recoveryController)
        recoveryWindow.isReleasedWhenClosed = false
        recoveryWindow.close()

        var onboardingSnapshotCalls = 0
        let onboardingController = PermissionOnboardingController(
            permissionSnapshotProvider: {
                onboardingSnapshotCalls += 1
                return missingSnapshot
            },
            isTapRunningProvider: { false },
            onFinished: { _ in }
        )
        let onboardingWindow = NSWindow(contentViewController: onboardingController)
        onboardingWindow.isReleasedWhenClosed = false
        onboardingWindow.close()

        let delegate = AppDelegate()
        delegate.permissionWindowController = NSWindowController(window: recoveryWindow)
        delegate.onboardingWindowController = NSWindowController(window: onboardingWindow)
        XCTAssertFalse(delegate.isPermissionRecoveryVisible)
        XCTAssertFalse(delegate.isOnboardingVisible)

        // Reset counters after window/controller initialization.
        recoveryRefreshCalls = 0
        recoveryLatestStatusCalls = 0
        recoverySnapshotCalls = 0
        onboardingSnapshotCalls = 0

        delegate.applicationDidBecomeActive(
            Notification(name: NSApplication.didBecomeActiveNotification)
        )

        XCTAssertEqual(recoveryRefreshCalls, 0)
        XCTAssertEqual(recoveryLatestStatusCalls, 0)
        XCTAssertEqual(recoverySnapshotCalls, 0)
        XCTAssertEqual(onboardingSnapshotCalls, 0)
    }

    @MainActor
    private func withCleanIdentityDefaults(_ body: () -> Void) {
        let defaults = UserDefaults.standard
        let keys = [
            ProcessIdentity.onboardingCompletedDefaultsKey,
            ProcessIdentity.onboardingPathDefaultsKey,
            ProcessIdentity.onboardingCDHashDefaultsKey,
            ProcessIdentity.onboardingDesignatedRequirementDefaultsKey,
            ProcessIdentity.accessibilityGrantedCDHashDefaultsKey
        ]
        var saved: [String: Any] = [:]
        for key in keys {
            if let existing = defaults.object(forKey: key) {
                saved[key] = existing
            }
            defaults.removeObject(forKey: key)
        }
        defer {
            for key in keys {
                if let value = saved[key] {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        body()
    }

    @MainActor
    func testOrdinaryMissingCapabilitiesUseSecondaryRelaunchAndCollapsedMismatchGuidance() {
        _ = NSApplication.shared
        withCleanIdentityDefaults {
            let missingSnapshot = PermissionSnapshot(
                canListenTap: false,
                canUseAX: true,
                canPostEvents: false
            )
            let status = PermissionCoordinator.Status(
                snapshot: missingSnapshot,
                tapRunning: false,
                recommendsRelaunchForAX: false
            )
            let controller = PermissionRecoveryController(
                permissionSnapshotProvider: { missingSnapshot },
                bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
                siblingPathsProvider: { [] },
                refreshCoordinatorStatus: { _ in status },
                latestCoordinatorStatusProvider: { status },
                engineStateProvider: {
                    PermissionRecoveryController.EngineState(
                        isEnabled: true,
                        isSecureInputActive: false,
                        hasAttemptedTapStart: false
                    )
                }
            )
            _ = controller.view

            let loc = LocalizationManager.shared
            let copy = PermissionCopy.localized(using: loc)

            XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
            XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunch"))
            // Accessibility granted with Input Monitoring missing is PermissionRecoveryGuidancePolicy's
            // `.skippedInputMonitoring` state (#453), which carries its own secondary-tone guidance.
            XCTAssertEqual(controller.guidanceTextForTesting, loc.s("recovery.guidance.skippedInputMonitoring"))
            XCTAssertEqual(controller.guidanceTextColorForTesting, DevTypeTheme.textSecondary)
            XCTAssertFalse(
                controller.guidanceTextForTesting.contains(loc.s("permission.identity.settingsMismatch.intro"))
            )

            // Technical mismatch and TCC reset copy starts collapsed behind the disclosure toggle.
            XCTAssertEqual(controller.extendedGuidanceToggleForTesting?.isHidden, false)
            XCTAssertTrue(controller.isExtendedGuidanceHiddenForTesting)

            // Expanding the disclosure reveals mismatch, legacy bundle ID, and stale TCC guidance.
            controller.extendedGuidanceToggleForTesting?.performClick(nil)
            XCTAssertFalse(controller.isExtendedGuidanceHiddenForTesting)
            let extended = controller.extendedGuidanceTextForTesting
            XCTAssertTrue(extended.contains(loc.s("permission.identity.settingsMismatch.intro")))
            XCTAssertTrue(
                extended.contains(
                    loc.s("permission.identity.settingsMismatch.binary", ProcessIdentity.shared.executablePath)
                )
            )
            XCTAssertTrue(extended.contains(copy.staleLegacyBundleIdGuidance))
            XCTAssertTrue(extended.contains(copy.staleTCCRecordGuidance))
        }
    }

    @MainActor
    func testPostRequestRelaunchRecommendationPromotesPrimaryCTAAndShowsRelaunchGuidance() {
        _ = NSApplication.shared
        withCleanIdentityDefaults {
            let missingSnapshot = PermissionSnapshot(
                canListenTap: false,
                canUseAX: false,
                canPostEvents: false
            )
            let initialStatus = PermissionCoordinator.Status(
                snapshot: missingSnapshot,
                tapRunning: false,
                recommendsRelaunchForAX: false
            )
            let controller = PermissionRecoveryController(
                permissionSnapshotProvider: { missingSnapshot },
                bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
                siblingPathsProvider: { [] },
                refreshCoordinatorStatus: { _ in initialStatus },
                latestCoordinatorStatusProvider: { initialStatus },
                engineStateProvider: {
                    PermissionRecoveryController.EngineState(
                        isEnabled: true,
                        isSecureInputActive: false,
                        hasAttemptedTapStart: false
                    )
                }
            )
            _ = controller.view

            let loc = LocalizationManager.shared
            let copy = PermissionCopy.localized(using: loc)

            XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
            XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunch"))
            XCTAssertEqual(controller.guidanceTextForTesting, loc.s("recovery.guidance.finishGranting"))

            let relaunchStatus = PermissionCoordinator.Status(
                snapshot: missingSnapshot,
                tapRunning: false,
                recommendsRelaunchForAX: true
            )
            controller.applyCoordinatorStatus(relaunchStatus)

            XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.primary)
            XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunchRecommended"))
            XCTAssertEqual(
                controller.guidanceTextForTesting,
                copy.relaunchAfterSettingsGuidance(missingNames: copy.missingCapabilityNames(missingSnapshot))
            )
            // PermissionRecoveryGuidancePolicy (#453) gives the post-request relaunch guidance a warning tone.
            XCTAssertEqual(controller.guidanceTextColorForTesting, DevTypeTheme.statusOrange)
            XCTAssertEqual(controller.extendedGuidanceToggleForTesting?.isHidden, false)
            XCTAssertTrue(controller.isExtendedGuidanceHiddenForTesting)
        }
    }

    @MainActor
    func testIdentityChangeAndAccessibilityResetPreserveOrangeWarningAndPrimaryRelaunch() {
        _ = NSApplication.shared
        withCleanIdentityDefaults {
            let defaults = UserDefaults.standard
            let loc = LocalizationManager.shared
            let missingSnapshot = PermissionSnapshot(
                canListenTap: false,
                canUseAX: false,
                canPostEvents: false
            )
            let status = PermissionCoordinator.Status(
                snapshot: missingSnapshot,
                tapRunning: false,
                recommendsRelaunchForAX: false
            )

            // Case 1: binary identity changed (stored onboarding path differs from current path).
            defaults.set(true, forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
            defaults.set("/Users/tester/Old/DevType.app", forKey: ProcessIdentity.onboardingPathDefaultsKey)

            let identityController = PermissionRecoveryController(
                permissionSnapshotProvider: { missingSnapshot },
                bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
                refreshCoordinatorStatus: { _ in status },
                latestCoordinatorStatusProvider: { status },
                engineStateProvider: {
                    PermissionRecoveryController.EngineState(
                        isEnabled: true,
                        isSecureInputActive: false,
                        hasAttemptedTapStart: false
                    )
                }
            )
            _ = identityController.view

            XCTAssertEqual(identityController.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.primary)
            XCTAssertEqual(identityController.relaunchButtonForTesting?.title, loc.s("recovery.relaunchRecommended"))
            XCTAssertEqual(identityController.guidanceTextColorForTesting, DevTypeTheme.statusOrange)
            XCTAssertTrue(identityController.guidanceTextForTesting.contains(loc.s("permission.identity.changed")))

            // Case 2: Accessibility previously granted for this binary, now reset.
            defaults.removeObject(forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
            defaults.removeObject(forKey: ProcessIdentity.onboardingPathDefaultsKey)
            let currentHash = ProcessIdentity.shared.cachedCodeDirectoryHash ?? "test-cdhash"
            defaults.set(currentHash, forKey: ProcessIdentity.accessibilityGrantedCDHashDefaultsKey)

            let resetController = PermissionRecoveryController(
                permissionSnapshotProvider: { missingSnapshot },
                bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
                refreshCoordinatorStatus: { _ in status },
                latestCoordinatorStatusProvider: { status },
                engineStateProvider: {
                    PermissionRecoveryController.EngineState(
                        isEnabled: true,
                        isSecureInputActive: false,
                        hasAttemptedTapStart: false
                    )
                }
            )
            _ = resetController.view

            XCTAssertEqual(resetController.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.primary)
            XCTAssertEqual(resetController.relaunchButtonForTesting?.title, loc.s("recovery.relaunchRecommended"))
            XCTAssertEqual(resetController.guidanceTextColorForTesting, DevTypeTheme.statusOrange)
            XCTAssertTrue(resetController.guidanceTextForTesting.contains(loc.s("permission.identity.changed")))
        }
    }
}
