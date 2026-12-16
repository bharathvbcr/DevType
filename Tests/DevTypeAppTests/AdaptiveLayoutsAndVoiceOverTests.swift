import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AdaptiveLayoutsAndVoiceOverTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.resetSimulation()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeRecordingCoordinator(
        recorded: @escaping (String, NSAccessibilityPriorityLevel, Bool) -> Void
    ) -> VoiceOverAnnouncementCoordinator {
        VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: recorded,
            schedule: { _, block in
                block()
                return {}
            }
        )
    }

    private func walkClosedKeyViewLoop(startingAt start: NSView, limit: Int = 64) -> [NSView] {
        var visited: [NSView] = [start]
        var current = start.nextKeyView
        while let next = current, next !== start, visited.count < limit {
            visited.append(next)
            current = next.nextKeyView
        }
        XCTAssertTrue(
            current === start,
            "Expected key-view loop starting at \(type(of: start)) to close back on itself"
        )
        return visited
    }

    private func makeRecoverableSession(text: String = "Recovered dictation text") -> RecoverableVoiceSession {
        let snapshot = VoiceSessionSnapshot(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            speechProvider: SpeechProviderDescriptor(
                id: "test.speech",
                displayName: "Test Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "test.correction",
                displayName: "Test Correction",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(bundleIdentifier: "com.example.target", processIdentifier: 42)
        )
        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: FileManager.default.temporaryDirectory,
            audioFileURL: nil,
            rawTranscript: RawTranscript(
                text: text,
                localeIdentifier: "en_US",
                providerID: "test.speech",
                modelVersion: "1"
            ),
            finalTranscript: nil,
            receipt: nil,
            isDelivered: false
        )
    }

    // MARK: - Requirement 1: Label-safe CapsuleButton

    func testCapsuleButtonAccessibilityLabelProviderPreservesCapabilityContextAcrossTitleUpdates() {
        let defaultButton = CapsuleButton(title: "Save", style: .primary)
        XCTAssertEqual(defaultButton.accessibilityLabel(), "Save")
        defaultButton.title = "Saved"
        XCTAssertEqual(defaultButton.accessibilityLabel(), "Saved")

        let capabilityButton = CapsuleButton(title: "Request", style: .primary)
        capabilityButton.accessibilityLabelProvider = { "\($0) — Accessibility" }
        XCTAssertEqual(capabilityButton.accessibilityLabel(), "Request — Accessibility")

        capabilityButton.title = "Granted"
        XCTAssertEqual(capabilityButton.accessibilityLabel(), "Granted — Accessibility")

        capabilityButton.accessibilityLabelProvider = nil
        XCTAssertEqual(capabilityButton.accessibilityLabel(), "Granted")
    }

    // MARK: - Requirements 1 & 2: PermissionRecoveryController labels and VoiceOver coordinator

    func testPermissionRecoveryPreservesCapabilityLabelsAndAnnouncesTransitionsAndSettingsFailure() throws {
        var announced: [(String, NSAccessibilityPriorityLevel, Bool)] = []
        let coordinator = makeRecordingCoordinator { message, priority, allowDuringVoiceCapture in
            announced.append((message, priority, allowDuringVoiceCapture))
        }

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

        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { missingSnapshot },
            refreshCoordinatorStatus: { _ in missingStatus },
            latestCoordinatorStatusProvider: { missingStatus },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: false
                )
            },
            announcementCoordinator: coordinator
        )
        _ = controller.view

        let loc = LocalizationManager.shared
        let axButton = try XCTUnwrap(controller.accessibilityRequestButtonForTesting)
        let inputButton = try XCTUnwrap(controller.inputMonitoringRequestButtonForTesting)
        let postButton = try XCTUnwrap(controller.postEventRequestButtonForTesting)

        XCTAssertEqual(
            axButton.accessibilityLabel(),
            "\(loc.s("recovery.request")) — \(loc.s("recovery.cap.accessibility"))"
        )
        XCTAssertEqual(
            inputButton.accessibilityLabel(),
            "\(loc.s("recovery.request")) — \(loc.s("recovery.cap.inputMonitoring"))"
        )
        XCTAssertEqual(
            postButton.accessibilityLabel(),
            "\(loc.s("recovery.request")) — \(loc.s("recovery.cap.postEvents"))"
        )
        XCTAssertTrue(announced.isEmpty, "Initial render must not emit a spurious transition announcement")

        // Transition Accessibility to granted.
        let axGrantedStatus = PermissionCoordinator.Status(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false),
            tapRunning: false,
            recommendsRelaunchForAX: false
        )
        controller.applyCoordinatorStatus(axGrantedStatus)

        XCTAssertEqual(
            axButton.accessibilityLabel(),
            "\(loc.s("recovery.granted")) — \(loc.s("recovery.cap.accessibility"))"
        )
        XCTAssertEqual(announced.count, 1)
        XCTAssertTrue(announced[0].0.contains(loc.s("recovery.cap.accessibility")))
        XCTAssertFalse(announced[0].2, "Announcements must respect voice-capture suppression by default")

        // Repeating the identical status must not duplicate announcements.
        controller.applyCoordinatorStatus(axGrantedStatus)
        XCTAssertEqual(announced.count, 1)

        // Failed System Settings open must announce once and deduplicate repeats.
        let failedURL = try XCTUnwrap(URL(string: "x-apple.systempreferences:com.apple.preference.security"))
        let failedResult = SettingsDeepLinker.OpenResult(
            modernURL: failedURL,
            legacyURL: failedURL,
            usedModern: true,
            didOpen: false
        )
        controller.presentOpenResultForTesting(failedResult, kind: .accessibility, didRequest: false)
        XCTAssertEqual(announced.count, 2)
        controller.presentOpenResultForTesting(failedResult, kind: .accessibility, didRequest: false)
        XCTAssertEqual(announced.count, 2, "Identical Settings open failure must be deduplicated")
    }

    // MARK: - Requirements 2 & 4: PermissionDiagnosticsController announcements and wrapping

    func testPermissionDiagnosticsAnnouncesReloadFilterCopyAndExportOutcomes() {
        var announced: [(String, NSAccessibilityPriorityLevel, Bool)] = []
        let coordinator = makeRecordingCoordinator { message, priority, allowDuringVoiceCapture in
            announced.append((message, priority, allowDuringVoiceCapture))
        }
        let controller = PermissionDiagnosticsController(announcementCoordinator: coordinator)
        _ = controller.view

        let loc = LocalizationManager.shared
        let sampleReport = "Line 1 permission ok\nLine 2 tap error\nLine 3 ready"

        // Log reload completion
        controller.applyReportForTesting(sampleReport)
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.ready", sampleReport.count))

        // Filtered line count (deduplicated)
        controller.triggerLogFilterForTesting("error")
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.filtered", 1, 3))
        let countAfterFilter = announced.count
        controller.triggerLogFilterForTesting("error")
        XCTAssertEqual(announced.count, countAfterFilter, "Identical filter count must be deduplicated")

        // Copy success & failure
        controller.completeLogCopyForTesting(succeeded: true)
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.copied", "Line 2 tap error".count))

        controller.completeLogCopyForTesting(succeeded: false)
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.copyFailed"))

        // Log export success & failure
        let exportURL = URL(fileURLWithPath: "/tmp/DevType-Diagnostics-Test.txt")
        controller.completeLogExportForTesting(to: exportURL) { _, _ in }
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.exported", exportURL.lastPathComponent))

        enum ExportStubError: Error { case diskFull }
        controller.completeLogExportForTesting(to: exportURL) { _, _ in
            throw ExportStubError.diskFull
        }
        XCTAssertEqual(announced.last?.0, loc.s("diagnostics.logs.exportFailed"))

        // Crash bundle export success & failure
        let bundleURL = URL(fileURLWithPath: "/tmp/DevType-Crash-Test.zip")
        controller.handleCrashBundleExportResultForTesting(
            .success(
                CrashBundleExportResult(
                    destinationURL: bundleURL,
                    entryNames: ["summary.txt"],
                    ipsIncluded: true,
                    totalBytes: 512
                )
            )
        )
        XCTAssertEqual(announced.last?.0, loc.s("crash.status.exported", bundleURL.lastPathComponent))

        controller.handleCrashBundleExportResultForTesting(.failure(ExportStubError.diskFull))
        XCTAssertEqual(announced.last?.0, loc.s("crash.status.exportFailed"))
    }

    func testPermissionDiagnosticsWrapsCDHashAndDesignatedRequirementWithoutClipping() {
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let controller = PermissionDiagnosticsController()
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(PermissionRecoveryWindowLayout.minimumContentSize)

        let longRequirement = "identifier \"com.bharathvbcr.DevType\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[subject.OU] = \"ABCDE12345\""
        let cdHash = "0123456789abcdef0123456789abcdef01234567"
        controller.apply(
            PermissionDiagnosticsController.Evidence(
                bundleID: "com.bharathvbcr.DevType",
                appPath: "/Applications/DevType.app",
                cdHash: cdHash,
                designatedRequirement: longRequirement,
                siblingPaths: [],
                injectHealth: "All permissions granted"
            )
        )
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let cdHashLabel = controller.cdHashLabelForTesting
        let reqLabel = controller.designatedRequirementLabelForTesting

        XCTAssertFalse(cdHashLabel.isHidden)
        XCTAssertFalse(reqLabel.isHidden)
        XCTAssertEqual(cdHashLabel.lineBreakMode, .byCharWrapping)
        XCTAssertEqual(reqLabel.lineBreakMode, .byCharWrapping)
        XCTAssertTrue(cdHashLabel.stringValue.contains(cdHash))
        XCTAssertTrue(reqLabel.stringValue.contains(longRequirement))

        for label in [cdHashLabel, reqLabel] {
            let width = max(1, label.bounds.width)
            XCTAssertLessThanOrEqual(
                label.frame.maxX,
                (label.superview?.bounds.width ?? width) + 1,
                "Label must not overflow card trailing bound"
            )
            let required = ceil(
                label.attributedStringValue.boundingRect(
                    with: NSSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                ).height
            )
            let cellDecoration = (label.font?.pointSize ?? 11) + 4
            XCTAssertGreaterThanOrEqual(
                label.bounds.height + cellDecoration,
                required,
                "Wrapped label clipped vertically (width=\(width), height=\(label.bounds.height), required=\(required))"
            )
        }
    }

    // MARK: - Requirements 3 & 7: Onboarding sandbox label and resizable window

    func testOnboardingSandboxFieldHasLocalizedAccessibilityLabelAndTitleUIElement() throws {
        let controller = PermissionOnboardingController(onFinished: { _ in })
        _ = controller.view
        let loc = LocalizationManager.shared

        XCTAssertEqual(
            controller.sandboxFieldForTesting.accessibilityLabel(),
            loc.s("onboarding.sandbox.title")
        )
        XCTAssertTrue(
            (controller.sandboxFieldForTesting.accessibilityTitleUIElement() as? NSView)
                === controller.sandboxTitleLabelForTesting
        )

        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let onboardingBody = try SourceTree.functionBody(
            "func openOnboarding(_ sender: Any? = nil)",
            in: windowsSource
        )
        XCTAssertTrue(
            onboardingBody.contains("window.styleMask = [.titled, .closable, .miniaturizable, .resizable]")
        )
        XCTAssertTrue(
            onboardingBody.contains("window.minSize = NSSize(width: 620, height: 640)")
        )
    }

    // MARK: - Requirement 6: AdaptiveButtonBar reflow and key-view loop

    func testRecoveredDictationAdaptiveButtonBarWrapsAt15xWithoutOverflowAndPreservesTabOrder() throws {
        let controller = RecoveredDictationWindowController(session: makeRecoverableSession())
        let window = try XCTUnwrap(controller.window)
        let buttonBar = try XCTUnwrap(controller.buttonBarForTesting)
        let contentView = try XCTUnwrap(window.contentView)

        // Single-row baseline at wide width and 1.0x text scale.
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        window.setContentSize(NSSize(width: 720, height: 460))
        contentView.layoutSubtreeIfNeeded()
        XCTAssertFalse(buttonBar.isWrapped)

        let initialFirst = try XCTUnwrap(window.initialFirstResponder as? NSView)
        let singleRowLoop = walkClosedKeyViewLoop(startingAt: initialFirst)
        let expectedButtons = buttonBar.arrangedButtons
        XCTAssertEqual(Array(singleRowLoop.dropFirst()), expectedButtons)

        // Reflow to two leading-bounded rows at minimum 520x340 and 1.5x text scale.
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        window.setContentSize(NSSize(width: 520, height: 340))
        contentView.layoutSubtreeIfNeeded()
        buttonBar.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        XCTAssertTrue(buttonBar.isWrapped)
        XCTAssertEqual(buttonBar.rowCountForTesting, 2)
        for button in expectedButtons where !button.isHidden {
            let rectInWindow = button.convert(button.bounds, to: contentView)
            XCTAssertGreaterThanOrEqual(rectInWindow.minX, 0, "Button must not overflow leading edge")
            XCTAssertLessThanOrEqual(rectInWindow.maxX, contentView.bounds.width + 0.5, "Button must not overflow trailing edge")
            XCTAssertGreaterThanOrEqual(rectInWindow.minY, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxY, contentView.bounds.height + 0.5)
        }

        let wrappedLoop = walkClosedKeyViewLoop(startingAt: initialFirst)
        XCTAssertEqual(Array(wrappedLoop.dropFirst()), expectedButtons)
    }

    func testOnboardingAdaptiveButtonBarFitsWithin620x640At15xAndPreservesTabOrder() throws {
        let missing = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { missing },
            isTapRunningProvider: { false },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.minSize = NSSize(width: 620, height: 640)
        let contentView = try XCTUnwrap(window.contentView)

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        controller.setStepForTesting(.inputMonitoring)
        contentView.layoutSubtreeIfNeeded()
        controller.footerButtonBarForTesting?.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let buttonBar = try XCTUnwrap(controller.footerButtonBarForTesting)
        let visibleFooterButtons = buttonBar.arrangedButtons.filter { !$0.isHidden }
        XCTAssertEqual(visibleFooterButtons.count, 5, "Step 2 with missing permissions displays all 5 footer buttons")
        XCTAssertTrue(buttonBar.isWrapped, "Five footer buttons at 1.5x and 620pt width must wrap into two rows")

        for button in visibleFooterButtons {
            let rectInWindow = button.convert(button.bounds, to: contentView)
            XCTAssertGreaterThanOrEqual(rectInWindow.minX, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxX, contentView.bounds.width + 0.5)
            XCTAssertGreaterThanOrEqual(rectInWindow.minY, 0)
            XCTAssertLessThanOrEqual(rectInWindow.maxY, contentView.bounds.height + 0.5)
        }

        controller.focusManagerForTesting.rebuildNow()
        let activeViews = controller.focusManagerForTesting.activeViews
        let footerIndices = visibleFooterButtons.compactMap { button in
            activeViews.firstIndex(where: { $0 === button })
        }
        XCTAssertEqual(footerIndices.count, visibleFooterButtons.count)
        XCTAssertEqual(footerIndices, footerIndices.sorted(), "Tab order must traverse visible footer buttons in reading order")
    }

    // MARK: - Requirement 5: Preferences sidebar scaling and scrolling

    func testPreferencesSidebarScalesUpTo256AndScrollsWithoutOverlappingFooterAt15x() throws {
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 720, height: 560))
        window.minSize = NSSize(width: 720, height: 560)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        let widthConstraint = try XCTUnwrap(controller.sidebarWidthConstraintForTesting)
        XCTAssertEqual(widthConstraint.constant, 196, accuracy: 0.5)

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        contentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(widthConstraint.constant, 256, accuracy: 0.5)

        let navScroll = try XCTUnwrap(controller.navScrollViewForTesting)
        let hairline = try XCTUnwrap(controller.sidebarHairlineForTesting)
        let engineCaption = try XCTUnwrap(controller.engineCaptionForTesting)
        let statusPill = try XCTUnwrap(controller.engineStatusPillForTesting)

        XCTAssertEqual(navScroll.borderType, .noBorder)
        XCTAssertTrue(navScroll.hasVerticalScroller)

        let navRect = navScroll.convert(navScroll.bounds, to: contentView)
        let hairlineRect = hairline.convert(hairline.bounds, to: contentView)
        let captionRect = engineCaption.convert(engineCaption.bounds, to: contentView)
        let pillRect = statusPill.convert(statusPill.bounds, to: contentView)

        XCTAssertFalse(navRect.intersects(hairlineRect), "navScrollView must never overlap sidebarHairline")
        XCTAssertFalse(navRect.intersects(captionRect), "navScrollView must never overlap engineCaption")
        XCTAssertFalse(navRect.intersects(pillRect), "navScrollView must never overlap statusPill")
        XCTAssertGreaterThanOrEqual(
            navRect.minY,
            hairlineRect.maxY + 9.5,
            "navScrollView must stay pinned above sidebarHairline with a 10pt gap"
        )
    }
}
