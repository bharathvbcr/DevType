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
            isApplicationActiveProvider: { true },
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

    // MARK: - AdaptiveButtonBar multi-row & AdaptiveFlowRow layout tests

    private func collectSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        func walk(_ view: NSView) {
            if let match = view as? T {
                result.append(match)
            }
            for child in view.subviews {
                walk(child)
            }
        }
        walk(root)
        return result
    }

    private func enclosingCardContentView(for view: NSView) -> NSView? {
        var current = view.superview
        while let candidate = current {
            if let card = candidate as? GlassCardView {
                return card.contentView
            }
            current = candidate.superview
        }
        return nil
    }

    private func assertNoHorizontalOverflowOrOverlap(
        views: [NSView],
        within container: NSView,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let visible = views.filter { !$0.isHidden }
        var rects: [(NSView, NSRect)] = []
        for view in visible {
            let rect = view.convert(view.bounds, to: container)
            XCTAssertGreaterThanOrEqual(
                rect.minX,
                -0.5,
                "\(context): control \(type(of: view)) overflowed leading edge (minX=\(rect.minX))",
                file: file,
                line: line
            )
            XCTAssertLessThanOrEqual(
                rect.maxX,
                container.bounds.width + 0.5,
                "\(context): control \(type(of: view)) overflowed trailing edge (maxX=\(rect.maxX), width=\(container.bounds.width))",
                file: file,
                line: line
            )
            rects.append((view, rect))
        }
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                let insetA = rects[i].1.insetBy(dx: 0.5, dy: 0.5)
                let insetB = rects[j].1.insetBy(dx: 0.5, dy: 0.5)
                XCTAssertFalse(
                    insetA.intersects(insetB),
                    "\(context): controls overlapped (\(rects[i].1) vs \(rects[j].1))",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testAdaptiveButtonBarLeadingFlowWrapsIntoMultipleRowsAndPreservesReadingOrder() {
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let buttons = [
            CapsuleButton(title: "Collect Orphaned Images", symbol: "trash", style: .secondary),
            CapsuleButton(title: "Retry Secret Cleanup", symbol: "key", style: .secondary),
            CapsuleButton(title: "Repair Secret Storage", symbol: "wrench.and.screwdriver", style: .secondary),
            CapsuleButton(title: "Vault Recovery", symbol: "lock.shield", style: .secondary),
            CapsuleButton(title: "Reset Library", symbol: "arrow.counterclockwise", style: .destructive)
        ]
        let bar = AdaptiveButtonBar(buttons: buttons, horizontalSpacing: 8, rowSpacing: 8)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1_100, height: 300))
        host.addSubview(bar)
        let widthConstraint = bar.widthAnchor.constraint(equalToConstant: 1_100)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: host.topAnchor),
            bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            widthConstraint
        ])

        // Wide single-row baseline at 1.0x.
        host.layoutSubtreeIfNeeded()
        bar.layoutSubtreeIfNeeded()
        XCTAssertFalse(bar.isWrapped)
        XCTAssertEqual(bar.rowCountForTesting, 1)
        XCTAssertEqual(bar.subviews, buttons)

        // Narrow card width at 1.5x wraps onto 3+ leading-aligned rows with zero overflow.
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        widthConstraint.constant = 360
        host.frame.size.width = 360
        host.layoutSubtreeIfNeeded()
        bar.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(bar.isWrapped)
        XCTAssertGreaterThanOrEqual(bar.rowCountForTesting, 3)
        XCTAssertEqual(bar.subviews, buttons, "Subviews must remain permanently attached in reading order")
        assertNoHorizontalOverflowOrOverlap(views: buttons, within: bar, context: "AdaptiveButtonBar leadingFlow 1.5x")

        // Hiding buttons and calling invalidateLayout() reflows cleanly.
        buttons[1].isHidden = true
        buttons[2].isHidden = true
        bar.invalidateLayout()
        host.layoutSubtreeIfNeeded()
        bar.layoutSubtreeIfNeeded()
        assertNoHorizontalOverflowOrOverlap(views: buttons, within: bar, context: "AdaptiveButtonBar leadingFlow after hide")
        XCTAssertEqual(bar.subviews, buttons)
    }

    func testAdaptiveFlowRowWrapsMixedControlsPreservesMinWidthAndReadingOrder() {
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let label = DevTypeTheme.makeLabel("Endpoint:", style: .caption, color: DevTypeTheme.textSecondary)
        let popup = DevTypeTheme.makePopUpButton()
        popup.addItem(withTitle: "Automatic")
        let field = NSTextField()
        field.dtBindFont(style: .footnote)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Shortcut")
        let button = CapsuleButton(title: "Scan Models", symbol: "arrow.clockwise", style: .secondary)
        let pill = PillBadgeView(text: "Localhost only", tint: DevTypeTheme.statusGray, showsDot: false)

        let controls: [NSView] = [label, popup, field, recorder, button, pill]
        let flowRow = AdaptiveFlowRow(views: controls, horizontalSpacing: 8, rowSpacing: 8)

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 300))
        host.addSubview(flowRow)
        let widthConstraint = flowRow.widthAnchor.constraint(equalToConstant: 960)
        NSLayoutConstraint.activate([
            flowRow.topAnchor.constraint(equalTo: host.topAnchor),
            flowRow.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            widthConstraint
        ])

        host.layoutSubtreeIfNeeded()
        flowRow.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(flowRow.isWrapped)
        XCTAssertEqual(flowRow.rowCountForTesting, 1)
        XCTAssertEqual(flowRow.subviews, controls)

        // Narrow to 395pt at 1.5x Dynamic Type.
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        widthConstraint.constant = 395
        host.frame.size.width = 395
        host.layoutSubtreeIfNeeded()
        flowRow.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(flowRow.isWrapped)
        XCTAssertGreaterThanOrEqual(flowRow.rowCountForTesting, 2)
        XCTAssertGreaterThanOrEqual(field.bounds.width, 180 - 0.5, "Flexible text field must preserve minimum width")
        XCTAssertEqual(flowRow.subviews, controls, "Subviews must remain attached in reading order")
        assertNoHorizontalOverflowOrOverlap(views: controls, within: flowRow, context: "AdaptiveFlowRow 1.5x")

        // Toggling hidden state and calling invalidateLayout() updates layout cleanly.
        recorder.isHidden = true
        flowRow.invalidateLayout()
        host.layoutSubtreeIfNeeded()
        flowRow.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        assertNoHorizontalOverflowOrOverlap(views: controls, within: flowRow, context: "AdaptiveFlowRow after hide")
        XCTAssertEqual(flowRow.subviews, controls)
    }

    func testPreferencesPanesWrapButtonBarsAndFlowRowsWithoutOverflowAt720ptAnd15x() throws {
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.minSize = NSSize(width: 720, height: 560)
        let contentView = try XCTUnwrap(window.contentView)

        let previousProviderMode = AIPreferences.providerMode
        AIPreferences.providerMode = .localLLM
        defer { AIPreferences.providerMode = previousProviderMode }

        let tabs: [PreferencesTab] = [
            .general, .permissions, .snippets, .advanced, .hotkeys, .ai, .voice, .accessibility
        ]

        for tab in tabs {
            controller.select(tab)
            guard let pane = controller.children
                .compactMap({ $0 as? PreferencesPaneViewController })
                .first(where: { !$0.view.isHidden }) else {
                XCTFail("Expected active visible PreferencesPaneViewController for tab \(tab)")
                continue
            }

            if let voicePane = pane as? VoicePreferencesViewController {
                voicePane.voiceSpeechUnavailableContainer.isHidden = false
                voicePane.voiceSpeechUnavailableButtonBarForTesting?.invalidateLayout()
            }

            // 1.0x baseline at 800pt width.
            DevTypeAccessibility.textScaleOverride = 1.0
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
            window.setContentSize(NSSize(width: 800, height: 600))
            contentView.layoutSubtreeIfNeeded()
            pane.view.layoutSubtreeIfNeeded()
            contentView.layoutSubtreeIfNeeded()
            let focusOrderAt1x = PreferencesPaneViewController.collectFocusableViews(in: pane.view)

            // 1.5x Dynamic Type at 720pt minimum width.
            DevTypeAccessibility.textScaleOverride = 1.5
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
            window.setContentSize(NSSize(width: 720, height: 560))
            contentView.layoutSubtreeIfNeeded()
            pane.view.layoutSubtreeIfNeeded()
            contentView.layoutSubtreeIfNeeded()

            let buttonBars = collectSubviews(ofType: AdaptiveButtonBar.self, in: pane.view)
            let flowRows = collectSubviews(ofType: AdaptiveFlowRow.self, in: pane.view)
            XCTAssertFalse(
                buttonBars.isEmpty && flowRows.isEmpty,
                "Expected at least one AdaptiveButtonBar or AdaptiveFlowRow in tab \(tab)"
            )

            for bar in buttonBars where !bar.isHiddenOrHasHiddenAncestor {
                bar.layoutSubtreeIfNeeded()
                contentView.layoutSubtreeIfNeeded()
                let boundsOwner = enclosingCardContentView(for: bar) ?? bar
                assertNoHorizontalOverflowOrOverlap(
                    views: bar.arrangedButtons,
                    within: boundsOwner,
                    context: "Tab \(tab) AdaptiveButtonBar"
                )
            }

            for row in flowRows where !row.isHiddenOrHasHiddenAncestor {
                row.layoutSubtreeIfNeeded()
                contentView.layoutSubtreeIfNeeded()
                let boundsOwner = enclosingCardContentView(for: row) ?? row
                assertNoHorizontalOverflowOrOverlap(
                    views: row.arrangedViews,
                    within: boundsOwner,
                    context: "Tab \(tab) AdaptiveFlowRow"
                )
            }

            let focusOrderAt15x = PreferencesPaneViewController.collectFocusableViews(in: pane.view)
            XCTAssertEqual(
                focusOrderAt15x.map(ObjectIdentifier.init),
                focusOrderAt1x.map(ObjectIdentifier.init),
                "Key-view tab order must stay invariant between 1.0x and 1.5x in tab \(tab)"
            )
        }
    }

    func testDictationHistoryRetranscribeRowAndFooterWrapAt680ptAnd15xWithoutOverflow() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-history-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VoiceSessionStore(baseDirectory: base)
        let sessionID = VoiceSessionID()
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: Date(),
            speechProvider: SpeechProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
                displayName: "Apple Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
                displayName: "Built-in",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(bundleIdentifier: "com.example.App", processIdentifier: 42)
        )
        let dir = try store.createSession(snapshot: snapshot)
        try Data(repeating: 0x01, count: 512).write(to: dir.appendingPathComponent("capture.caf"))
        let raw = RawTranscript(
            text: "Sample dictation transcript for layout test.",
            localeIdentifier: "en_US",
            providerID: snapshot.speechProvider.id,
            modelVersion: "1"
        )
        try store.saveRawTranscript(raw, for: sessionID)
        try store.saveFinalTranscript(
            FinalTranscript(
                text: raw.text,
                rawTranscript: raw,
                correctionCandidate: nil,
                validationOutcome: .notApplicable
            ),
            for: sessionID
        )

        let controller = DictationHistoryWindowController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        let contentView = try XCTUnwrap(window.contentView)
        let retranscribeRow = try XCTUnwrap(controller.retranscribeFlowRowForTesting)
        let footerBar = try XCTUnwrap(controller.footerButtonBarForTesting)

        // 1.0x wide baseline.
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        window.setContentSize(NSSize(width: 960, height: 560))
        contentView.layoutSubtreeIfNeeded()
        retranscribeRow.layoutSubtreeIfNeeded()
        footerBar.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        let initialFirst = try XCTUnwrap(window.initialFirstResponder as? NSView)
        let loopAt1x = walkClosedKeyViewLoop(startingAt: initialFirst)

        // 680pt minimum window width at 1.5x Dynamic Type.
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        window.setContentSize(NSSize(width: 680, height: 520))
        contentView.layoutSubtreeIfNeeded()
        retranscribeRow.layoutSubtreeIfNeeded()
        footerBar.layoutSubtreeIfNeeded()
        contentView.layoutSubtreeIfNeeded()

        XCTAssertTrue(retranscribeRow.isWrapped, "retranscribeRow should wrap at 680pt and 1.5x")
        XCTAssertTrue(footerBar.isWrapped, "footerBar should wrap at 680pt and 1.5x")

        let retranscribeContainer = try XCTUnwrap(retranscribeRow.superview)
        assertNoHorizontalOverflowOrOverlap(
            views: retranscribeRow.arrangedViews,
            within: retranscribeContainer,
            context: "DictationHistory retranscribeRow 1.5x"
        )

        let footerContainer = try XCTUnwrap(footerBar.superview)
        assertNoHorizontalOverflowOrOverlap(
            views: footerBar.arrangedButtons,
            within: footerContainer,
            context: "DictationHistory footerButtonBar 1.5x"
        )

        let loopAt15x = walkClosedKeyViewLoop(startingAt: initialFirst)
        XCTAssertEqual(
            loopAt15x.map(ObjectIdentifier.init),
            loopAt1x.map(ObjectIdentifier.init),
            "DictationHistory key-view tab order must stay invariant across 1.0x and 1.5x"
        )
    }

    func testAppRulesEditorViewReactsToIncreaseContrastAndTextScale() throws {
        DevTypeAccessibility.textScaleOverride = 1.0
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-app-rules-theme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var announcements: [String] = []
        let ruleStore = AppRuleStore(
            fileURL: tempDir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { announcements.append($0) },
            feedbackSound: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let contentView = try XCTUnwrap(window.contentView)
        contentView.addSubview(editor)
        NSLayoutConstraint.activate([
            editor.topAnchor.constraint(equalTo: contentView.topAnchor),
            editor.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
        contentView.layoutSubtreeIfNeeded()

        // One row per setting (18) plus the app picker and the rule action buttons.
        XCTAssertEqual(editor.flowRowsForTesting.count, 20)
        XCTAssertEqual(editor.tableContainerForTesting.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(editor.feedbackBannerForTesting.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(editor.tableHeightConstraintForTesting?.constant ?? 0, 120, accuracy: 0.5)
        XCTAssertEqual(editor.settleDelayWidthConstraintForTesting?.constant ?? 0, 110, accuracy: 0.5)
        XCTAssertEqual(editor.keystrokeDelayWidthConstraintForTesting?.constant ?? 0, 110, accuracy: 0.5)
        XCTAssertEqual(editor.backspaceDelayWidthConstraintForTesting?.constant ?? 0, 110, accuracy: 0.5)

        // Toggle Increase Contrast + 1.5x Dynamic Type live at a constrained width so flow rows wrap.
        window.setContentSize(NSSize(width: 320, height: 640))
        DevTypeAccessibility.textScaleOverride = 1.5
        let highContrastSnapshot = ThemeSnapshot(textScale: 1.5, increaseContrast: true)
        ThemeEngine.shared.applySimulatedSnapshot(highContrastSnapshot)
        contentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(editor.tableContainerForTesting.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(editor.feedbackBannerForTesting.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(
            editor.tableHeightConstraintForTesting?.constant ?? 0,
            highContrastSnapshot.scaled(120),
            accuracy: 0.5
        )
        XCTAssertEqual(
            editor.settleDelayWidthConstraintForTesting?.constant ?? 0,
            highContrastSnapshot.scaled(110),
            accuracy: 0.5
        )
        XCTAssertEqual(
            editor.keystrokeDelayWidthConstraintForTesting?.constant ?? 0,
            highContrastSnapshot.scaled(110),
            accuracy: 0.5
        )
        XCTAssertEqual(
            editor.backspaceDelayWidthConstraintForTesting?.constant ?? 0,
            highContrastSnapshot.scaled(110),
            accuracy: 0.5
        )
        XCTAssertTrue(
            editor.flowRowsForTesting.contains { $0.rowCountForTesting > 1 },
            "Constrained card width at 1.5x text scale must wrap multi-control AdaptiveFlowRow rows"
        )

        // Validation feedback sets accessibilityLabel without duplicating accessibilityHelp.
        editor.bundleIDField.stringValue = "   "
        editor.saveRuleTapped()
        let expectedEmptyError = LocalizationManager.shared.s("prefs.general.deliveryRules.error.emptyBundleID")
        XCTAssertEqual(editor.feedbackLabelForTesting.accessibilityLabel(), expectedEmptyError)
        XCTAssertNil(editor.feedbackLabelForTesting.accessibilityHelp())
        XCTAssertEqual(announcements.last, expectedEmptyError)

        // Saving and removing a rule each post a localized VoiceOver confirmation.
        editor.bundleIDField.stringValue = "com.example.Editor"
        editor.saveRuleTapped()
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("prefs.general.appRules.announced.saved", "com.example.Editor")
        )

        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.removeSelectedRuleTapped()
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("prefs.general.appRules.announced.removed", "com.example.Editor")
        )
    }

    func testGeneralPreferencesPinsAppRulesEditorToCardWidth() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-general-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ruleStore = AppRuleStore(fileURL: tempDir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let controller = GeneralPreferencesViewController(ruleStore: ruleStore)
        let rootView = controller.view
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = rootView
        rootView.layoutSubtreeIfNeeded()

        let editor = controller.appRulesEditor
        let parentStack = try XCTUnwrap(editor.superview)
        let hasEqualWidthConstraint = parentStack.constraints.contains { constraint in
            constraint.isActive
                && constraint.relation == .equal
                && constraint.firstAttribute == .width
                && constraint.secondAttribute == .width
                && (
                    (constraint.firstItem === editor && constraint.secondItem === parentStack)
                        || (constraint.firstItem === parentStack && constraint.secondItem === editor)
                )
        }
        XCTAssertTrue(
            hasEqualWidthConstraint,
            "PreferencesPaneViewController.stackInCard must pin AppRulesEditorView to stack.widthAnchor"
        )
    }
}
