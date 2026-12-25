import AppKit
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

@MainActor
final class OnboardingSandboxHomeChecklistTests: XCTestCase {
    private final class MarkedTextStubView: NSTextView {
        var simulatedHasMarkedText = false

        override func hasMarkedText() -> Bool {
            simulatedHasMarkedText
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// An enabled engine for Home constructions that need live listening. `isEnabled` writes
    /// the user-paused default, so the previous value is restored when the test ends.
    private func makeListeningEngine() throws -> EventTapEngine {
        let defaults = UserDefaults.standard
        let pausedKey = ProcessIdentity.userPausedDefaultsKey
        let previousPausedValue = defaults.object(forKey: pausedKey)
        addTeardownBlock {
            if let previousPausedValue {
                defaults.set(previousPausedValue, forKey: pausedKey)
            } else {
                defaults.removeObject(forKey: pausedKey)
            }
        }
        let engine = EventTapEngine()
        engine.isEnabled = true
        return engine
    }

    func testHomeChecklistShowsSetupCompletionAndPermanentDismissal() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-checklist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        checklistStore.markLiveExpansionCompleted(inSetup: true)

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let views = descendants(of: controller.view)
        let loc = LocalizationManager.shared

        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("home.checklist.title")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.completedInSetup")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.progress", 1, 5)))

        let checklistRows = views.compactMap { $0 as? HomeChecklistRowButton }
        XCTAssertEqual(checklistRows.count, OnboardingChecklistStore.totalMilestoneCount)
        for row in checklistRows {
            let nestedButtons = descendants(of: row).compactMap { $0 as? NSButton }.filter { $0 !== row }
            XCTAssertTrue(nestedButtons.isEmpty, "Checklist row must expose a single unified button control")
        }

        let dismissButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("dismissChecklistTapped")
            }
        )
        dismissButton.performClick(nil)

        XCTAssertTrue(checklistStore.isDismissed)
        XCTAssertFalse(checklistStore.shouldShowChecklist)

        let recreated = HomeViewController(
            store: store,
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let dismissAfterReload = descendants(of: recreated.view)
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("dismissChecklistTapped") }
        let card = dismissAfterReload?.superview?.superview?.superview
        XCTAssertEqual(card?.isHidden, true)
    }

    func testHomeScratchpadRendersDynamicStarterTriggerChipsFromStore() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-chips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let expectedTriggers = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
            .map(\.triggerKeyword)
        XCTAssertFalse(expectedTriggers.isEmpty)

        let controller = HomeViewController(
            store: store,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let chips = descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(chips.map(\.snippet.triggerKeyword), expectedTriggers)
    }

    func testOnboardingFinishRoutesToHomeAfterEndSetupActivation() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")

        let endRange = try XCTUnwrap(windowsSource.range(of: "PermissionRequester.shared.endSetupActivation()"))
        let openHomeRange = try XCTUnwrap(windowsSource.range(of: "self?.openPreferences(nil, tab: .home)"))
        XCTAssertLessThan(
            endRange.lowerBound,
            openHomeRange.lowerBound,
            "Home must open after endSetupActivation() restores .accessory activation policy"
        )
        XCTAssertTrue(onboardingSource.contains("StarterTriggers.select(from: store.loadSnippets()"))
        XCTAssertTrue(onboardingSource.contains("ProcessIdentity.canFinishOnboarding("))
    }

    func testHomeChecklistShowsAIReadinessForMacOS14AndRunsSandboxTransform() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.ai.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var capturedInputs: [String] = []
        let engine = try makeListeningEngine()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            aiAvailabilityProvider: { .unavailable(.unsupportedOS) },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in true },
            launchAISandbox: { input, _, onComplete, _ in
                capturedInputs.append(input)
                onComplete("DevType keeps your snippets local.")
            },
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(labels.contains(loc.s("home.checklist.ai.status.requiresMacOS26")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.vault.status.biometryEnabled", "Touch ID")))

        let tryAIButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        tryAIButton.performClick(nil)

        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.editorTextView.string, loc.s("home.try.aiSample"))
        XCTAssertEqual(sheet.statusSymbolNameForTesting, "exclamationmark.triangle.fill")

        let sheetViews = descendants(of: sheet.view)
        let openPrefsBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.openPreferences")
            }
        )
        XCTAssertFalse(openPrefsBtn.isHidden)
        XCTAssertTrue(openPrefsBtn.isEnabled)

        let transformBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        XCTAssertTrue(transformBtn.isEnabled)
        transformBtn.performClick(nil)

        XCTAssertEqual(capturedInputs, [loc.s("home.try.aiSample")])
        XCTAssertEqual(sheet.editorTextView.string, "DevType keeps your snippets local.")
        XCTAssertTrue(checklistStore.isAITransformCompleted)

        let updatedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.progress", 1, 5)))
        AISandboxSheet.dismiss()

        // When listening is active and scratchField has user text, opening the sandbox
        // pre-seeds the sheet editor with scratchField without modifying scratchField.
        let scratchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        scratchField.stringValue = "Draft paragraph from scratchpad"

        let shortcutLauncher = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        shortcutLauncher.performClick(nil)

        XCTAssertTrue(AISandboxSheet.isOpen)
        let seededSheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(seededSheet.editorTextView.string, "Draft paragraph from scratchpad")
        seededSheet.tryTransformTapped()
        XCTAssertEqual(capturedInputs.count, 2)
        XCTAssertEqual(capturedInputs.last, "Draft paragraph from scratchpad")
        XCTAssertEqual(scratchField.stringValue, "Draft paragraph from scratchpad")
        AISandboxSheet.dismiss()
    }

    /// All three Home AI entry points open the dedicated always-editable `AISandboxSheet`
    /// even when keyboard listening is inactive (Limited Mode, Accessibility-only, paused),
    /// without calling `openPermissionRecovery` or touching the disabled `scratchField`.
    func testHomeAISandboxOpensAcrossAllTriggersWhenListeningIsInactive() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.aiGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        let engine = try makeListeningEngine()
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var capturedInputs: [String] = []
        var openRecoveryCalls = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            aiAvailabilityProvider: { .available },
            launchAISandbox: { input, _, onComplete, _ in
                capturedInputs.append(input)
                onComplete("transformed: \(input)")
            },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: { openRecoveryCalls += 1 }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertFalse(scratchField.isEnabled)

        let aiRow = try XCTUnwrap(
            views.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        XCTAssertTrue(
            (aiRow.accessibilityLabel() ?? "").contains(loc.s("home.checklist.action.tryNow")),
            "the AI checklist row always offers Try Now when incomplete, even with listening off"
        )

        // 1. Getting Started AI row opens AISandboxSheet in Accessibility-only mode.
        aiRow.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        let firstSheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertTrue(firstSheet.editorTextView.isEditable)
        XCTAssertEqual(firstSheet.editorTextView.string, loc.s("home.try.aiSample"))
        firstSheet.editorTextView.string = "Custom Limited Mode draft"
        firstSheet.updateActionStates()
        firstSheet.tryTransformTapped()
        XCTAssertEqual(capturedInputs, ["Custom Limited Mode draft"])
        XCTAssertEqual(firstSheet.editorTextView.string, "transformed: Custom Limited Mode draft")
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertEqual(scratchField.stringValue, "")
        XCTAssertFalse(scratchField.isEnabled)
        AISandboxSheet.dismiss()

        // 2. Try AI on text button opens AISandboxSheet in Limited Mode (no permissions).
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        controller.refresh()
        let tryAIButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiAction")
            }
        )
        tryAIButton.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        AISandboxSheet.dismiss()

        // 3. Active Shortcuts AI launcher opens AISandboxSheet when paused.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        engine.isEnabled = false
        tapRunning = false
        controller.refresh()
        let launcher = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        launcher.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        AISandboxSheet.dismiss()
    }

    func testAISandboxSheetControlsWhitespaceGatingResetCopyCancelAndElevatedPanelLevel() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let suiteName = "com.devtype.tests.aiSandboxSheet.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())

        var copiedValues: [String] = []
        var capturedAboveWindow: NSWindow?
        var shouldCancelNextTransform = true

        AISandboxSheet.present(
            from: nil,
            initialText: "Initial text",
            readinessText: "Apple Intelligence ready on this Mac",
            checklistStore: checklistStore,
            clipboardWriter: { value in
                copiedValues.append(value)
                return true
            },
            launchTransform: { input, aboveWindow, onComplete, onCancel in
                capturedAboveWindow = aboveWindow
                if shouldCancelNextTransform {
                    onCancel()
                } else {
                    onComplete("Edited: \(input)")
                }
            }
        )

        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        let sheetViews = descendants(of: sheet.view)

        let transformBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        let moreActionsBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions")
            }
        )
        let moreMenu = try XCTUnwrap(moreActionsBtn.menu)
        let copyItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.copy") }
        )
        let resetItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.reset") }
        )
        let doneBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.done")
            }
        )

        // Whitespace-only text disables Try AI Transform and Copy.
        sheet.editorTextView.string = "   \n\t  "
        sheet.updateActionStates()
        XCTAssertFalse(transformBtn.isEnabled)
        XCTAssertFalse(copyItem.isEnabled)

        // Reset Sample restores home.try.aiSample and re-enables actions.
        moreMenu.performActionForItem(at: moreMenu.index(of: resetItem))
        XCTAssertEqual(sheet.editorTextView.string, LocalizationManager.shared.s("home.try.aiSample"))
        XCTAssertTrue(transformBtn.isEnabled)
        XCTAssertTrue(copyItem.isEnabled)

        // Canceling a transform keeps the sheet open and does not mark the milestone complete.
        transformBtn.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertNotNil(capturedAboveWindow)
        XCTAssertFalse(checklistStore.isAITransformCompleted)

        // Elevated floating panel level sits strictly above the modal sheet window level.
        let elevated = FloatingPanelChrome.elevatedLevel(above: capturedAboveWindow)
        XCTAssertGreaterThan(elevated.rawValue, NSWindow.Level.modalPanel.rawValue)
        XCTAssertGreaterThan(elevated.rawValue, (capturedAboveWindow?.level.rawValue ?? 0))

        // Completing a transform updates the editor, marks the milestone, and Copy copies the result.
        shouldCancelNextTransform = false
        transformBtn.performClick(nil)
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertTrue(sheet.editorTextView.string.hasPrefix("Edited: "))

        moreMenu.performActionForItem(at: moreMenu.index(of: copyItem))
        XCTAssertEqual(copiedValues, [sheet.editorTextView.string])

        // Done dismisses the sheet.
        doneBtn.performClick(nil)
        XCTAssertFalse(AISandboxSheet.isOpen)
    }

    func testAISandboxSheetEmitsLocalizedVoiceOverAnnouncementsOnTransformAndReset() throws {
        _ = NSApplication.shared
        let previousLanguage = LocalizationManager.shared.language
        defer {
            DevTypeAccessibility.announcementObserverForTesting = nil
            AISandboxSheet.dismiss()
            LocalizationManager.shared.language = previousLanguage
        }

        for language in AppLanguage.allCases where language != .system {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            var announcements: [String] = []
            DevTypeAccessibility.announcementObserverForTesting = { message, _ in
                announcements.append(message)
            }

            let suiteName = "com.devtype.tests.aiSandboxAnnouncements.\(language.rawValue).\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())

            var cancelNext = true
            AISandboxSheet.present(
                from: nil,
                initialText: "Initial text",
                readinessText: "Ready",
                loc: loc,
                checklistStore: checklistStore,
                launchTransform: { input, _, onComplete, onCancel in
                    if cancelNext {
                        onCancel()
                    } else {
                        onComplete("Updated: \(input)")
                    }
                }
            )

            let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
            let sheetViews = descendants(of: sheet.view)
            let transformBtn = try XCTUnwrap(
                sheetViews.compactMap { $0 as? NSButton }.first {
                    $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
                }
            )
            let moreActionsBtn = try XCTUnwrap(
                sheetViews.compactMap { $0 as? NSPopUpButton }.first {
                    $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions")
                }
            )
            let moreMenu = try XCTUnwrap(moreActionsBtn.menu)
            let resetItem = try XCTUnwrap(
                moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.reset") }
            )

            // Cancelling clears active transform session and restores focus to editorTextView.
            transformBtn.performClick(nil)
            XCTAssertFalse(sheet.hasActiveTransformSessionForTesting)
            XCTAssertTrue(sheet.view.window?.firstResponder === sheet.editorTextView)

            // Completing a transform announces the localized transformed status.
            cancelNext = false
            announcements.removeAll()
            transformBtn.performClick(nil)
            XCTAssertTrue(
                announcements.contains(loc.s("home.aiSandbox.status.transformed")),
                "\(language.rawValue): expected transform completion announcement, got \(announcements)"
            )

            // Undoing a transform announces the localized undo status.
            announcements.removeAll()
            sheet.undoLastTransformFromMenu()
            XCTAssertTrue(
                announcements.contains(loc.s("ai.undo.restored")),
                "\(language.rawValue): expected undo announcement, got \(announcements)"
            )

            // Resetting the sample announces the localized reset status.
            announcements.removeAll()
            moreMenu.performActionForItem(at: moreMenu.index(of: resetItem))
            XCTAssertTrue(
                announcements.contains(loc.s("home.aiSandbox.status.reset")),
                "\(language.rawValue): expected sample reset announcement, got \(announcements)"
            )

            AISandboxSheet.dismiss()
        }
    }

    func testAISandboxSheetFooterHoldsThreeControlsAt15xAndReportsLiveRegionStatus() throws {
        _ = NSApplication.shared
        let savedTextScale = DevTypeAccessibility.textScaleOverride
        var announcements: [String] = []
        var postedNotifications: [(Any, NSAccessibility.Notification)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        DevTypeAccessibility.accessibilityNotificationObserverForTesting = { element, notification in
            postedNotifications.append((element, notification))
        }
        defer {
            DevTypeAccessibility.announcementObserverForTesting = nil
            DevTypeAccessibility.accessibilityNotificationObserverForTesting = nil
            AISandboxSheet.dismiss()
            DevTypeAccessibility.textScaleOverride = savedTextScale
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: savedTextScale ?? 1.0))
        }

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let loc = LocalizationManager.shared
        AISandboxSheet.present(
            from: nil,
            initialText: "Initial sandbox text",
            readinessText: "Ready",
            loc: loc,
            clipboardWriter: { _ in true },
            launchTransform: { input, _, onComplete, _ in
                onComplete("Transformed: \(input)")
            }
        )

        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        sheet.view.layoutSubtreeIfNeeded()
        let sheetViews = descendants(of: sheet.view)

        let actionBar = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSStackView }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.actionBar")
            }
        )
        // Some macOS versions draw a button's title or image with a nested NSControl of their own.
        let footerControls = descendants(of: actionBar).compactMap { $0 as? NSControl }.filter { control in
            var ancestor = control.superview
            while let view = ancestor, view !== actionBar {
                if view is NSControl { return false }
                ancestor = view.superview
            }
            return true
        }
        XCTAssertEqual(footerControls.count, 3, "AISandboxSheet footer must hold exactly three controls")

        let moreActionsBtn = try XCTUnwrap(
            footerControls.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions")
            }
        )
        let doneBtn = try XCTUnwrap(
            footerControls.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.done")
            }
        )
        let transformBtn = try XCTUnwrap(
            footerControls.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        let rootBounds = sheet.view.bounds
        for control in [moreActionsBtn, doneBtn, transformBtn] as [NSControl] {
            let rectInRoot = control.convert(control.bounds, to: sheet.view)
            XCTAssertTrue(
                rootBounds.insetBy(dx: -1, dy: -1).contains(rectInRoot),
                "Footer control \(control.identifier?.rawValue ?? "") must not clip at 1.5x text scale"
            )
        }

        let statusLabel = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSTextField }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.status")
            }
        )
        let moreMenu = try XCTUnwrap(moreActionsBtn.menu)
        let copyItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.copy") }
        )
        let resetItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.reset") }
        )

        // Transform, undo, copy, and reset all update the unified status banner and emit live-region AX updates.
        let transitions: [(String, () -> Void)] = [
            (loc.s("home.aiSandbox.status.transformed"), { transformBtn.performClick(nil) }),
            (loc.s("ai.undo.restored"), { sheet.undoLastTransformFromMenu() }),
            (loc.s("home.aiSandbox.status.copied"), { moreMenu.performActionForItem(at: moreMenu.index(of: copyItem)) }),
            (loc.s("home.aiSandbox.status.reset"), { moreMenu.performActionForItem(at: moreMenu.index(of: resetItem)) })
        ]
        for (expectedStatus, trigger) in transitions {
            announcements.removeAll()
            postedNotifications.removeAll()
            trigger()
            XCTAssertEqual(statusLabel.stringValue, expectedStatus)
            XCTAssertTrue(announcements.contains(expectedStatus))
            XCTAssertTrue(
                postedNotifications.contains { $0.1 == DevTypeAccessibility.liveRegionChangedNotification },
                "Expected AXLiveRegionChanged notification for status '\(expectedStatus)'"
            )
        }
    }

    func testHomeAndAISandboxGateOnAIEnabledAndOfferPreferencesRecovery() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let standardDefaults = UserDefaults.standard
        let previousShortcutsDisabled = standardDefaults.object(forKey: HotkeyPreferences.shortcutsDisabledKey)
        let previousAIPaletteShortcut = standardDefaults.object(forKey: HotkeyPreferences.aiPaletteKey)
        defer {
            if let previousShortcutsDisabled {
                standardDefaults.set(previousShortcutsDisabled, forKey: HotkeyPreferences.shortcutsDisabledKey)
            } else {
                standardDefaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
            }
            if let previousAIPaletteShortcut {
                standardDefaults.set(previousAIPaletteShortcut, forKey: HotkeyPreferences.aiPaletteKey)
            } else {
                standardDefaults.removeObject(forKey: HotkeyPreferences.aiPaletteKey)
            }
        }
        HotkeyPreferences.shortcutsDisabled = false
        HotkeyPreferences.aiPaletteShortcut = DevTypeShortcut.aiPaletteDefault

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-disabled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.aiDisabled.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let notificationCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: notificationCenter)
        var isAIEnabled = false
        var openAIPreferencesCalls = 0
        var launchTransformCalls = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            aiAvailabilityProvider: { .available },
            aiEnabledProvider: { isAIEnabled },
            launchAISandbox: { _, _, onComplete, _ in
                launchTransformCalls += 1
                onComplete("should not run")
            },
            openAIPreferences: { openAIPreferencesCalls += 1 },
            notificationCenter: notificationCenter
        )

        let loc = LocalizationManager.shared
        let initialViews = descendants(of: controller.view)
        let initialLabels = initialViews.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(initialLabels.contains(loc.s("home.checklist.ai.status.disabled")))
        XCTAssertFalse(initialLabels.contains(loc.s("home.checklist.ai.status.ready")))

        let aiRow = try XCTUnwrap(
            initialViews.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        let aiRowAXLabel = aiRow.accessibilityLabel() ?? ""
        XCTAssertTrue(aiRowAXLabel.contains(loc.s("home.checklist.action.openAIPreferences")))
        XCTAssertFalse(aiRowAXLabel.contains(loc.s("home.checklist.action.tryNow")))

        // Incomplete disabled-AI checklist row routes to Preferences -> AI instead of opening the sandbox.
        aiRow.performClick(nil)
        XCTAssertEqual(openAIPreferencesCalls, 1)
        XCTAssertFalse(AISandboxSheet.isOpen)

        // Scratchpad Try AI button also routes directly to Preferences -> AI while AI is off.
        let tryAIButton = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiAction")
            }
        )
        tryAIButton.performClick(nil)
        XCTAssertEqual(openAIPreferencesCalls, 2)
        XCTAssertFalse(AISandboxSheet.isOpen)

        // Active Shortcuts AI pill is muted with textTertiary while AI is disabled and routes to Preferences -> AI.
        let shortcutLauncher = try XCTUnwrap(
            initialViews.compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        let aiPillLabel = try XCTUnwrap(
            descendants(of: shortcutLauncher).compactMap { $0 as? NSTextField }.first
        )
        XCTAssertTrue(aiPillLabel.textColor === DevTypeTheme.textTertiary)

        shortcutLauncher.performClick(nil)
        XCTAssertEqual(openAIPreferencesCalls, 3)
        XCTAssertFalse(AISandboxSheet.isOpen)

        // Presenting AISandboxSheet directly while AI is disabled disables Try AI Transform and offers Preferences recovery.
        AISandboxSheet.present(
            from: nil,
            initialText: loc.s("home.try.aiSample"),
            aiReadiness: .disabled,
            loc: loc,
            checklistStore: checklistStore,
            launchTransform: { _, _, onComplete, _ in
                launchTransformCalls += 1
                onComplete("should not run")
            },
            onOpenAIPreferences: { openAIPreferencesCalls += 1 }
        )
        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.statusSymbolNameForTesting, "exclamationmark.triangle.fill")

        let sheetViews = descendants(of: sheet.view)
        let transformBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        let moreActionsBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSPopUpButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions")
            }
        )
        let moreMenu = try XCTUnwrap(moreActionsBtn.menu)
        let copyItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.copy") }
        )
        let resetItem = try XCTUnwrap(
            moreMenu.items.first { $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.reset") }
        )
        let doneBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.done")
            }
        )
        let openPrefsBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.openPreferences")
            }
        )

        XCTAssertFalse(transformBtn.isEnabled)
        XCTAssertTrue(sheet.editorTextView.isEditable)
        XCTAssertTrue(moreActionsBtn.isEnabled)
        XCTAssertTrue(copyItem.isEnabled)
        XCTAssertTrue(resetItem.isEnabled)
        XCTAssertTrue(doneBtn.isEnabled)
        XCTAssertFalse(openPrefsBtn.isHidden)
        XCTAssertTrue(openPrefsBtn.isEnabled)
        XCTAssertNotNil(openPrefsBtn.nextKeyView)

        moreMenu.performActionForItem(at: moreMenu.index(of: resetItem))
        XCTAssertFalse(transformBtn.isEnabled)

        sheet.tryTransformTapped()
        XCTAssertEqual(launchTransformCalls, 0)

        openPrefsBtn.performClick(nil)
        XCTAssertFalse(AISandboxSheet.isOpen)
        XCTAssertEqual(openAIPreferencesCalls, 4)

        // Completed AI milestone stays checked when AI is disabled, shows disabled subtitle,
        // and still routes directly to Preferences -> AI instead of opening the sandbox.
        checklistStore.markAITransformCompleted()
        controller.refresh()
        let completedViews = descendants(of: controller.view)
        let completedLabels = completedViews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertTrue(completedLabels.contains(loc.s("home.checklist.progress", 1, 5)))
        XCTAssertTrue(completedLabels.contains(loc.s("home.checklist.ai.status.disabled")))

        let completedAIRow = try XCTUnwrap(
            completedViews.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        completedAIRow.performClick(nil)
        XCTAssertEqual(openAIPreferencesCalls, 5)
        XCTAssertFalse(AISandboxSheet.isOpen)

        // Preference change notification immediately refreshes Home when AI is re-enabled.
        isAIEnabled = true
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
        let reenabledLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(reenabledLabels.contains(loc.s("home.checklist.ai.status.ready")))
        XCTAssertFalse(reenabledLabels.contains(loc.s("home.checklist.ai.status.disabled")))
        XCTAssertTrue(aiPillLabel.textColor === DevTypeTheme.accent)
    }

    func testAIPreferencesTogglePostsPreferencesChangedNotification() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let previousAIEnabled = defaults.object(forKey: AIPreferences.enabledKey)
        defer {
            if let previousAIEnabled {
                defaults.set(previousAIEnabled, forKey: AIPreferences.enabledKey)
            } else {
                defaults.removeObject(forKey: AIPreferences.enabledKey)
            }
        }
        AIPreferences.isEnabled = true

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let loc = LocalizationManager.shared
        let aiSwitch = try XCTUnwrap(
            descendants(of: pane.view).compactMap { $0 as? NSSwitch }.first {
                $0.accessibilityLabel() == loc.s("prefs.ai.enable")
            }
        )

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        aiSwitch.performClick(nil)
        XCTAssertFalse(AIPreferences.isEnabled)
        XCTAssertEqual(notificationCount, 1)
    }

    func testHomeQuickActionAndVaultChecklistOpenSecretManager() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.vault.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var openVaultCount = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            openSecretManager: { openVaultCount += 1 },
            aiAvailabilityProvider: { .available },
            biometricAvailabilityProvider: { .passwordOnly },
            requireBiometryProvider: { _ in true }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(labels.contains(loc.s("home.checklist.ai.status.ready")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.vault.status.passwordEnabled")))

        let quickVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.quickActions.openVault")
            }
        )
        quickVaultButton.performClick(nil)
        XCTAssertEqual(openVaultCount, 1)

        let setUpVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            }
        )
        setUpVaultButton.performClick(nil)
        XCTAssertEqual(openVaultCount, 2)
    }

    func testHomeVaultMilestoneRequiresBiometryWhenAvailableAndRoutesSetupOpener() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-vault-biometry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("snippets.json")
        let secret = SecretModel(title: "API Key")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: [secret])
        ).write(to: libraryURL)
        let store = SnippetStore(fileURL: libraryURL)

        let suiteName = "com.devtype.tests.homeChecklist.vaultBiometry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var requireBiometry = false
        var quickOpenCount = 0
        var setupOpenCount = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            openSecretManager: { quickOpenCount += 1 },
            openSecretManagerForSetup: { setupOpenCount += 1 },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in requireBiometry }
        )
        _ = controller.view

        XCTAssertFalse(
            checklistStore.isSecretVaultConfigured,
            "Saving a secret while Touch ID protection is off must not complete the vault milestone"
        )

        let views = descendants(of: controller.view)
        let quickVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.quickActions.openVault")
            }
        )
        quickVaultButton.performClick(nil)
        XCTAssertEqual(quickOpenCount, 1)
        XCTAssertEqual(setupOpenCount, 0)

        let setUpVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            }
        )
        setUpVaultButton.performClick(nil)
        XCTAssertEqual(quickOpenCount, 1)
        XCTAssertEqual(setupOpenCount, 1)

        requireBiometry = true
        controller.refresh()
        XCTAssertTrue(
            checklistStore.isSecretVaultConfigured,
            "Enabling Touch ID protection with an existing secret must complete the vault milestone"
        )

        let completedVaultButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            }
        )
        // #466 keeps routing the completed row through the setup opener; the Secret Manager itself
        // keeps the setup banner hidden once the vault is configured (SecretManagementTests).
        completedVaultButton.performClick(nil)
        XCTAssertEqual(quickOpenCount, 1)
        XCTAssertEqual(setupOpenCount, 2)
    }

    func testAITransformFlowRunMarksChecklistCompleteOnLocalTransform() throws {
        let suiteName = "com.devtype.tests.aiFlowChecklist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer {
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        var output: String?
        AITransformFlow.run(
            input: "**hello**",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil,
            checklistStore: checklistStore,
            onInject: { text, _, _ in output = text }
        )

        XCTAssertEqual(output, "hello")
        XCTAssertTrue(checklistStore.isAITransformCompleted)
    }

    func testHomeScratchpadDisablesTypingAndRoutesRecoveryWhenInactiveAndRestoresWhenActive() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let pausedKey = ProcessIdentity.userPausedDefaultsKey
        let previousPausedValue = defaults.object(forKey: pausedKey)
        defer {
            if let previousPausedValue {
                defaults.set(previousPausedValue, forKey: pausedKey)
            } else {
                defaults.removeObject(forKey: pausedKey)
            }
        }

        let suiteName = "com.devtype.tests.homeScratchpadGating.\(UUID().uuidString)"
        let checklistDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { checklistDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-gating-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let expectedTriggers = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
            .map(\.triggerKeyword)
        XCTAssertFalse(expectedTriggers.isEmpty)

        let engine = EventTapEngine()
        engine.isEnabled = true

        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var resumeTapCalls = 0
        var openRecoveryCalls = 0

        let checklistStore = OnboardingChecklistStore(
            defaults: checklistDefaults,
            notificationCenter: NotificationCenter()
        )
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: { resumeTapCalls += 1 },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: { openRecoveryCalls += 1 }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)

        let chips = views.compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(chips.map(\.snippet.triggerKeyword), expectedTriggers)
        XCTAssertTrue(chips.allSatisfy { !$0.isEnabled })

        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertFalse(scratchField.isEnabled)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.inactive"))

        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("home.try.hint.inactive")))

        let recoveryButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("scratchpadRecoveryTapped")
            }
        )
        XCTAssertFalse(recoveryButton.isHidden)
        XCTAssertEqual(recoveryButton.title, loc.s("home.try.action.enableListening"))

        // Missing permissions routes inline recovery and checklist CTA to Permission Recovery.
        recoveryButton.performClick(nil)
        XCTAssertEqual(openRecoveryCalls, 1)
        XCTAssertEqual(resumeTapCalls, 0)

        let checklistAction = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("focusScratchpadMilestoneTapped")
            }
        )
        checklistAction.performClick(nil)
        XCTAssertEqual(openRecoveryCalls, 2)
        XCTAssertEqual(resumeTapCalls, 0)

        // Paused with permissions granted routes inline recovery to resumeTap().
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        engine.isEnabled = false
        tapRunning = false
        controller.refresh()

        XCTAssertFalse(scratchField.isEnabled)
        XCTAssertFalse(recoveryButton.isHidden)
        XCTAssertEqual(recoveryButton.title, loc.s("home.action.resume"))
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.paused"))
        let pausedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(pausedLabels.contains(loc.s("home.try.hint.paused")))
        recoveryButton.performClick(nil)
        XCTAssertTrue(engine.isEnabled)
        XCTAssertEqual(resumeTapCalls, 1)
        XCTAssertEqual(openRecoveryCalls, 2)

        // Active live listening restores scratchpad and starter chips.
        tapRunning = true
        engine.isEnabled = true
        controller.refresh()

        let activeChips = descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(activeChips.map(\.snippet.triggerKeyword), expectedTriggers)
        XCTAssertTrue(activeChips.allSatisfy(\.isEnabled))
        XCTAssertTrue(scratchField.isEnabled)
        XCTAssertTrue(recoveryButton.isHidden)
        let activeLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(activeLabels.contains(loc.s("home.try.hint.dynamic")))
    }

    func testOnboardingDoneSandboxGatesOnKeyboardListeningAndRestoresWhenActive() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-gating-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingSandboxGating.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var testExpansionCalls = 0
        var openedSettingsKinds: [PermissionKind] = []

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            isEngineEnabledProvider: { true },
            runTestExpansionHandler: { _ in testExpansionCalls += 1 },
            openSettingsHandler: { openedSettingsKinds.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let initialChipCount = controller.sandboxChipsForTesting.count
        XCTAssertGreaterThan(initialChipCount, 0)
        XCTAssertFalse(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertTrue(controller.sandboxChipsForTesting.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.inactiveHint"))
        XCTAssertEqual(
            controller.sandboxFieldForTesting.placeholderString,
            loc.s("onboarding.sandbox.inactivePlaceholder")
        )
        XCTAssertFalse(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertFalse(controller.sandboxOpenSettingsButtonForTesting.isHidden)

        controller.sandboxTestExpansionButtonForTesting.performClick(nil)
        controller.sandboxOpenSettingsButtonForTesting.performClick(nil)
        XCTAssertEqual(testExpansionCalls, 1)
        XCTAssertEqual(openedSettingsKinds, [.inputMonitoring])

        // Input Monitoring granted while tap is still stopped hides Open Settings but stays gated.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertFalse(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.stoppedHint"))
        XCTAssertEqual(
            controller.sandboxFieldForTesting.placeholderString,
            loc.s("onboarding.sandbox.stoppedPlaceholder")
        )
        XCTAssertTrue(controller.sandboxOpenSettingsButtonForTesting.isHidden)
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.sandboxChipsForTesting.count, initialChipCount)

        // Live refresh turning listening active restores typing without duplicating starter chips.
        tapRunning = true
        controller.renderForTesting()
        XCTAssertTrue(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertEqual(controller.sandboxChipsForTesting.count, initialChipCount)
        XCTAssertTrue(controller.sandboxChipsForTesting.allSatisfy(\.isEnabled))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.hint"))
    }

    func testOnboardingSandboxConsumesReturnWithoutFinishingAndAllowsEscapeAndIME() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-return-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingSandboxReturn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var finishedCount = 0
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: checklistStore,
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { true },
            sandboxChipExpansionHandler: { _, resolved, _, targetField, completion in
                targetField.stringValue = resolved.text
                completion(.succeeded)
            },
            onFinished: { _ in finishedCount += 1 }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let sandboxField = controller.sandboxFieldForTesting
        XCTAssertTrue(sandboxField.delegate === controller)
        XCTAssertEqual(controller.primaryButtonForTesting?.keyEquivalent, "\r")

        let editor = MarkedTextStubView()
        editor.simulatedHasMarkedText = false

        // Non-empty unverified text in sandboxField consumes Return without finishing.
        sandboxField.stringValue = ":em"
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // The first Escape clears the box; with nothing left in it, Escape passes through, as do
        // standard editing commands.
        for expected in [true, false] {
            XCTAssertEqual(
                controller.control(
                    sandboxField,
                    textView: editor,
                    doCommandBy: #selector(NSResponder.cancelOperation(_:))
                ),
                expected
            )
            XCTAssertTrue(sandboxField.stringValue.isEmpty)
        }
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.deleteBackward(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Active IME composition lets Return confirm the candidate text.
        editor.simulatedHasMarkedText = true
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Unrelated text fields are ignored by the onboarding sandbox delegate guard.
        editor.simulatedHasMarkedText = false
        let otherField = NSTextField()
        XCTAssertFalse(
            controller.control(
                otherField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Verify expansion via a starter chip tap, then confirm Return respects IME and button enablement.
        let chip = try XCTUnwrap(controller.sandboxChipsForTesting.first)
        chip.performClick(nil)
        XCTAssertFalse(controller.sandboxVerifiedBadgeForTesting.isHidden)
        XCTAssertEqual(finishedCount, 0)

        // Active IME composition after verification still lets Return confirm candidate text.
        editor.simulatedHasMarkedText = true
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Revoking Accessibility disables Finish; Return must not invoke primaryAction().
        editor.simulatedHasMarkedText = false
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, false)
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Once verified and Finish is enabled, Return activates primaryButton and invokes onFinished.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 1)
    }

    func testOnboardingSandboxEmptyFieldReturnFinishesWhenEnabled() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-empty-return-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingSandboxEmptyReturn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var finishedCount = 0
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: checklistStore,
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { true },
            onFinished: { _ in finishedCount += 1 }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let sandboxField = controller.sandboxFieldForTesting
        let editor = MarkedTextStubView()
        editor.simulatedHasMarkedText = false

        // Empty unverified sandboxField with disabled Finish consumes Return without finishing.
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, false)
        sandboxField.stringValue = ""
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Enabling Finish lets Return on an empty/whitespace-only unverified sandboxField invoke onFinished.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
        sandboxField.stringValue = "   "
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 1)
    }

    func testOnboardingSandboxChipTapExpandsSnippetAndVerifiesOnlyOnConfirmedOutcome() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-chip-expand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingChipExpand.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var nextOutcome: PermissionCoordinator.InjectOutcome = .postedUnverified
        var shouldWriteExpandedText = true
        var handlerCalls = 0
        var lastResolvedText = ""
        var sawClearedFieldBeforeWrite = false

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: checklistStore,
            defaults: defaults,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
            },
            isTapRunningProvider: { true },
            sandboxChipExpansionHandler: { _, resolved, _, targetField, completion in
                handlerCalls += 1
                lastResolvedText = resolved.text
                sawClearedFieldBeforeWrite = targetField.stringValue.isEmpty
                if shouldWriteExpandedText {
                    targetField.stringValue = resolved.text
                }
                completion(nextOutcome)
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let chip = try XCTUnwrap(controller.sandboxChipsForTesting.first)
        let sandboxField = controller.sandboxFieldForTesting

        // Unconfirmed outcome that wrote text keeps landed text, shows orange hint, and does not verify.
        sandboxField.stringValue = "stale text"
        nextOutcome = .postedUnverified
        shouldWriteExpandedText = true
        chip.performClick(nil)
        XCTAssertEqual(handlerCalls, 1)
        XCTAssertTrue(sawClearedFieldBeforeWrite)
        XCTAssertEqual(sandboxField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.unverified"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.unverified"))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)
        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)

        // Active chip feedback survives render() while permissions are unchanged.
        controller.renderForTesting()
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.unverified"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)

        // Refused outcome that leaves sandboxField empty restores prior text and reveals recovery actions.
        nextOutcome = .refused("Accessibility refused")
        shouldWriteExpandedText = false
        chip.performClick(nil)
        XCTAssertEqual(handlerCalls, 2)
        XCTAssertEqual(sandboxField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.refused"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.refused"))
        XCTAssertFalse(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Confirmed outcome without expanded text restores prior text, shows missing-text hint, and does not verify.
        nextOutcome = .succeeded
        shouldWriteExpandedText = false
        chip.performClick(nil)
        XCTAssertEqual(handlerCalls, 3)
        XCTAssertEqual(sandboxField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.missingText"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.missingText"))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)
        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)

        // Editing sandboxField clears transient chip error feedback.
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: sandboxField)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.hint"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.textSecondary)

        // Confirmed outcome (.degradedAXOnly) with expanded text marks setup verification complete.
        nextOutcome = .degradedAXOnly
        shouldWriteExpandedText = true
        chip.performClick(nil)
        XCTAssertEqual(handlerCalls, 4)
        XCTAssertEqual(sandboxField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.hint"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.textSecondary)
        XCTAssertTrue(checklistStore.isLiveExpansionCompleted)
        XCTAssertTrue(checklistStore.isLiveExpansionCompletedInSetup)
        XCTAssertFalse(controller.sandboxVerifiedBadgeForTesting.isHidden)
    }

    func testOnboardingSandboxChipTapSkipsInjectionOnFillInMacroFailureOrRefuse() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-chip-edges-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        _ = store.saveSnippets([
            SnippetModel(title: "Fill", triggerKeyword: ":fill", replacementText: "Hello %filltext:name=Name%"),
            SnippetModel(title: "Bad", triggerKeyword: ":bad", replacementText: "{{upper:abc%case:lower%}}def%caseend%"),
            SnippetModel(title: "Empty", triggerKeyword: ":empty", replacementText: "   "),
            SnippetModel(title: "OK", triggerKeyword: ":ok", replacementText: "Expanded ok")
        ])

        let suiteName = "com.devtype.tests.onboardingChipEdges.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        var handlerCalls = 0

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: checklistStore,
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { true },
            sandboxChipExpansionHandler: { _, _, _, _, completion in
                handlerCalls += 1
                completion(.succeeded)
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let sandboxField = controller.sandboxFieldForTesting
        sandboxField.stringValue = "keep prior text"

        let fillChip = try XCTUnwrap(controller.sandboxChipsForTesting.first { $0.snippet.triggerKeyword == ":fill" })
        fillChip.performClick(nil)
        XCTAssertTrue(fillChip.isChipSelected)
        XCTAssertEqual(sandboxField.placeholderString, loc.s("onboarding.sandbox.placeholder.single", ":fill"))
        XCTAssertEqual(sandboxField.stringValue, "keep prior text")
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.fillIn"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.fillIn"))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)
        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)

        let badChip = try XCTUnwrap(controller.sandboxChipsForTesting.first { $0.snippet.triggerKeyword == ":bad" })
        badChip.performClick(nil)
        XCTAssertTrue(badChip.isChipSelected)
        XCTAssertEqual(sandboxField.placeholderString, loc.s("onboarding.sandbox.placeholder.single", ":bad"))
        XCTAssertEqual(sandboxField.stringValue, "keep prior text")
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.macroFailed"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.macroFailed"))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        let emptyChip = try XCTUnwrap(controller.sandboxChipsForTesting.first { $0.snippet.triggerKeyword == ":empty" })
        emptyChip.performClick(nil)
        XCTAssertTrue(emptyChip.isChipSelected)
        XCTAssertEqual(sandboxField.placeholderString, loc.s("onboarding.sandbox.placeholder.single", ":empty"))
        XCTAssertEqual(sandboxField.stringValue, "keep prior text")
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.empty"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.empty"))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Simulate AX revoked so InjectionPlanner returns .refuse before the chip tap executes.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let okChip = try XCTUnwrap(controller.sandboxChipsForTesting.first { $0.snippet.triggerKeyword == ":ok" })
        okChip.performClick(nil)
        XCTAssertTrue(okChip.isChipSelected)
        XCTAssertEqual(sandboxField.placeholderString, loc.s("onboarding.sandbox.placeholder.single", ":ok"))
        XCTAssertEqual(sandboxField.stringValue, "keep prior text")
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.chip.refused"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("onboarding.sandbox.chip.refused"))
        XCTAssertFalse(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)
    }

    func testHomeStarterChipTapExpandsSnippetAndMarksChecklistOnlyOnConfirmedOutcome() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-chip-expand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.homeChipExpand.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var nextOutcome: PermissionCoordinator.InjectOutcome = .postedUnverified
        var shouldWriteExpandedText = true
        var handlerCalls = 0
        var lastResolvedText = ""
        var sawClearedFieldBeforeWrite = false

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: try makeListeningEngine(),
            resumeTap: {},
            starterChipExpansionHandler: { _, resolved, _, targetField, completion in
                handlerCalls += 1
                lastResolvedText = resolved.text
                sawClearedFieldBeforeWrite = targetField.stringValue.isEmpty
                if shouldWriteExpandedText {
                    targetField.stringValue = resolved.text
                }
                completion(nextOutcome)
            },
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
            },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let chip = try XCTUnwrap(views.compactMap { $0 as? StarterTriggerChipButton }.first)
        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )

        // Unconfirmed outcome that wrote text keeps landed text, shows orange hint, and does not mark completion.
        scratchField.stringValue = "prior scratch"
        nextOutcome = .postedUnverified
        shouldWriteExpandedText = true
        chip.performClick(nil)
        XCTAssertEqual(handlerCalls, 1)
        XCTAssertTrue(sawClearedFieldBeforeWrite)
        XCTAssertEqual(scratchField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.unverified"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.unverified"))
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Active chip feedback persists across refresh() while permissions are unchanged.
        controller.refresh()
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.unverified"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)

        // Refused outcome that leaves scratchField empty restores prior text and reveals recovery button.
        let refreshedChip = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }.first
        )
        nextOutcome = .refused("Accessibility refused")
        shouldWriteExpandedText = false
        refreshedChip.performClick(nil)
        XCTAssertEqual(handlerCalls, 2)
        XCTAssertEqual(scratchField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.refused"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.refused"))
        XCTAssertFalse(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Confirmed outcome without expanded text restores prior text, shows missing-text hint, and does not complete.
        nextOutcome = .succeeded
        shouldWriteExpandedText = false
        refreshedChip.performClick(nil)
        XCTAssertEqual(handlerCalls, 3)
        XCTAssertEqual(scratchField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.missingText"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.missingText"))
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Editing scratchField clears transient chip error feedback.
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: scratchField)
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.hint.dynamic"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.textSecondary)

        // Confirmed outcome with expanded text marks live expansion completed outside setup.
        let finalChip = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }.first
        )
        nextOutcome = .succeeded
        shouldWriteExpandedText = true
        finalChip.performClick(nil)
        XCTAssertEqual(handlerCalls, 4)
        XCTAssertEqual(scratchField.stringValue, lastResolvedText)
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.hint.dynamic"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.textSecondary)
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertTrue(checklistStore.isLiveExpansionCompleted)
        XCTAssertFalse(checklistStore.isLiveExpansionCompletedInSetup)
    }

    func testHomeStarterChipTapSkipsInjectionOnFillInMacroFailureOrRefuse() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-chip-edges-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        _ = store.saveSnippets([
            SnippetModel(title: "Fill", triggerKeyword: ":fill", replacementText: "Hello %filltext:name=Name%"),
            SnippetModel(title: "Bad", triggerKeyword: ":bad", replacementText: "{{upper:abc%case:lower%}}def%caseend%"),
            SnippetModel(title: "Empty", triggerKeyword: ":empty", replacementText: "   "),
            SnippetModel(title: "OK", triggerKeyword: ":ok", replacementText: "Expanded ok")
        ])

        let suiteName = "com.devtype.tests.homeChipEdges.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        defer { DevTypeAccessibility.announcementObserverForTesting = nil }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        var handlerCalls = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: try makeListeningEngine(),
            resumeTap: {},
            starterChipExpansionHandler: { _, _, _, _, completion in
                handlerCalls += 1
                completion(.succeeded)
            },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let chips = views.compactMap { $0 as? StarterTriggerChipButton }
        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        scratchField.stringValue = "keep scratch"

        let fillChip = try XCTUnwrap(chips.first { $0.snippet.triggerKeyword == ":fill" })
        fillChip.performClick(nil)
        XCTAssertTrue(fillChip.isChipSelected)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.single", ":fill"))
        XCTAssertEqual(scratchField.stringValue, "keep scratch")
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.fillIn"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.fillIn"))
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        let badChip = try XCTUnwrap(chips.first { $0.snippet.triggerKeyword == ":bad" })
        badChip.performClick(nil)
        XCTAssertTrue(badChip.isChipSelected)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.single", ":bad"))
        XCTAssertEqual(scratchField.stringValue, "keep scratch")
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.macroFailed"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.macroFailed"))
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        let emptyChip = try XCTUnwrap(chips.first { $0.snippet.triggerKeyword == ":empty" })
        emptyChip.performClick(nil)
        XCTAssertTrue(emptyChip.isChipSelected)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.single", ":empty"))
        XCTAssertEqual(scratchField.stringValue, "keep scratch")
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.empty"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.empty"))
        XCTAssertTrue(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)

        // Accessibility unavailable makes InjectionPlanner return .refuse while live listening is active.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let okChip = try XCTUnwrap(chips.first { $0.snippet.triggerKeyword == ":ok" })
        okChip.performClick(nil)
        XCTAssertTrue(okChip.isChipSelected)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.single", ":ok"))
        XCTAssertEqual(scratchField.stringValue, "keep scratch")
        XCTAssertEqual(controller.scratchHintLabelForTesting.stringValue, loc.s("home.try.chip.refused"))
        XCTAssertEqual(controller.scratchHintLabelForTesting.textColor, DevTypeTheme.statusOrange)
        XCTAssertEqual(announcements.last, loc.s("home.try.chip.refused"))
        XCTAssertFalse(controller.scratchRecoveryButtonForTesting.isHidden)
        XCTAssertEqual(handlerCalls, 0)
        XCTAssertFalse(checklistStore.isLiveExpansionCompleted)
    }

    func testDeferredOnboardingRoutesToHomeAfterEndSetupActivationAndSkipsWizardOnRelaunch() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let startupSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")

        XCTAssertTrue(windowsSource.contains("onDeferred:"))
        XCTAssertTrue(onboardingSource.contains("ProcessIdentity.markOnboardingDeferred("))
        XCTAssertTrue(startupSource.contains("ProcessIdentity.isOnboardingDeferred()"))
        // #475 promotes `.deferred` only once both Accessibility and Input Monitoring are granted.
        XCTAssertTrue(startupSource.contains("ProcessIdentity.promoteDeferredOnboardingIfReady("))
    }

    func testLaunchAndLiveStatusBothUpgradeAnAccessibilityOnlyPosture() throws {
        let startupSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        // handleCoordinatorStatus (live refresh) and presentOnboardingOrRecoveryIfNeeded (launch)
        // must both upgrade the stored posture once Input Monitoring is granted.
        XCTAssertEqual(
            startupSource.components(separatedBy: "ProcessIdentity.upgradeOnboardingPostureIfNeeded(").count - 1,
            2
        )
    }

    func testExpansionLabConfirmedSuccessPersistsChecklistAndUpdatesDoneSandboxBadge() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-lab-checklist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let setupSuite = "com.devtype.tests.labChecklist.inSetup.\(UUID().uuidString)"
        let setupDefaults = try XCTUnwrap(UserDefaults(suiteName: setupSuite))
        defer { setupDefaults.removePersistentDomain(forName: setupSuite) }
        let setupChecklist = OnboardingChecklistStore(defaults: setupDefaults, notificationCenter: .default)

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: setupChecklist,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
            },
            isTapRunningProvider: { false },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)

        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)
        XCTAssertFalse(controller.sandboxInactiveBadgeForTesting.isHidden)

        // Unverified or mismatched outcomes must not mark the checklist complete.
        XCTAssertFalse(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .postedUnverified,
                checklistStore: setupChecklist,
                inSetup: true
            )
        )
        XCTAssertFalse(setupChecklist.isLiveExpansionCompleted)
        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)

        // Confirmed success from Step 4 records inSetup: true and switches the sandbox badge to verified.
        XCTAssertTrue(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .degradedAXOnly,
                checklistStore: setupChecklist,
                inSetup: true
            )
        )
        XCTAssertTrue(setupChecklist.isLiveExpansionCompleted)
        XCTAssertTrue(setupChecklist.isLiveExpansionCompletedInSetup)
        XCTAssertFalse(controller.sandboxVerifiedBadgeForTesting.isHidden)
        XCTAssertTrue(controller.sandboxInactiveBadgeForTesting.isHidden)

        // Non-onboarding callers record inSetup: false.
        let standaloneSuite = "com.devtype.tests.labChecklist.standalone.\(UUID().uuidString)"
        let standaloneDefaults = try XCTUnwrap(UserDefaults(suiteName: standaloneSuite))
        defer { standaloneDefaults.removePersistentDomain(forName: standaloneSuite) }
        let standaloneChecklist = OnboardingChecklistStore(
            defaults: standaloneDefaults,
            notificationCenter: NotificationCenter()
        )
        XCTAssertTrue(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .succeeded,
                checklistStore: standaloneChecklist,
                inSetup: false
            )
        )
        XCTAssertTrue(standaloneChecklist.isLiveExpansionCompleted)
        XCTAssertFalse(standaloneChecklist.isLiveExpansionCompletedInSetup)

        // Source contract: onboarding passes inSetup: true while TestExpansionLab defaults to false.
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboardingSource.contains("checklistStore: checklistStore"))
        XCTAssertTrue(onboardingSource.contains("inSetup: true"))
    }

    func testHomeAISandboxCancelledRunEndsTheTransformSession() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.aiCancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var cancelledInputs: [String] = []
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: try makeListeningEngine(),
            resumeTap: {},
            aiAvailabilityProvider: { .available },
            launchAISandbox: { input, _, _, onCancel in
                cancelledInputs.append(input)
                onCancel()
            },
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )

        let tryAIButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        tryAIButton.performClick(nil)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        sheet.tryTransformTapped()

        XCTAssertEqual(cancelledInputs.count, 1)
        XCTAssertFalse(
            sheet.hasActiveTransformSessionForTesting,
            "a cancelled injected run must end the sheet's transform session"
        )
        XCTAssertFalse(checklistStore.isAITransformCompleted)
    }

    func testHomeRefreshesVisibleStatusChecklistAndScratchpadOnLiveStatusNotification() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-live-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeLiveStatus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let engine = try makeListeningEngine()
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var requireBiometry = false

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in requireBiometry },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)

        let loc = LocalizationManager.shared
        let initialViews = descendants(of: controller.view)
        let initialLabels = initialViews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        let scratchField = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertTrue(initialLabels.contains(loc.s("home.status.needsPermissions")))
        XCTAssertTrue(initialLabels.contains(loc.s("home.checklist.vault.status.biometryDisabled", "Touch ID")))
        XCTAssertFalse(scratchField.isEnabled)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        tapRunning = true
        requireBiometry = true
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()

        let updatedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains(loc.s("home.status.active")))
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.vault.status.biometryEnabled", "Touch ID")))
        XCTAssertTrue(scratchField.isEnabled)
    }

    func testHomeCoalescesRapidLiveStatusNotificationsAndPreservesScratchpadFocusAndText() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-coalesce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeCoalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let engine = try makeListeningEngine()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)

        let scratchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertTrue(scratchField.isEnabled)
        scratchField.stringValue = "draft text"
        XCTAssertTrue(window.makeFirstResponder(scratchField))

        let beforeRefreshCount = controller.refreshCount
        for _ in 0..<5 {
            liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        }
        drainMainQueue()

        XCTAssertEqual(
            controller.refreshCount,
            beforeRefreshCount + 1,
            "rapid live-status notifications must coalesce into a single refresh"
        )
        XCTAssertEqual(scratchField.stringValue, "draft text")
        let keepsFocus = window.firstResponder === scratchField ||
            (scratchField.currentEditor() != nil && window.firstResponder === scratchField.currentEditor())
        XCTAssertTrue(keepsFocus, "passive refresh must preserve scratchField focus")
    }

    func testHomeSkipsLiveStatusRefreshWhenDetachedOrHidden() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-hidden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeHidden.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            notificationCenter: liveStatusCenter
        )
        _ = controller.view

        let detachedBefore = controller.refreshCount
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, detachedBefore, "detached Home must skip live-status refreshes")

        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        controller.view.isHidden = true

        let hiddenBefore = controller.refreshCount
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, hiddenBefore, "hidden Home must skip live-status refreshes")
    }

    func testHomeCatchesUpOnALiveStatusChangeMissedWhileHiddenOrOrderedOut() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-catchup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeCatchUp.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        drainMainQueue()

        // The live-status gate skips a change while the window is ordered out; showing the
        // window again goes through viewWillAppear, which refreshes.
        window.orderOut(nil)
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        let orderedOut = controller.refreshCount
        window.orderFront(nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, orderedOut + 1, "re-showing the window must catch Home up")

        // Same for a hidden Home (another Preferences tab showing) that is revealed again.
        controller.view.isHidden = true
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        let hidden = controller.refreshCount
        controller.view.isHidden = false
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, hidden + 1, "revealing Home must catch it up")
    }

    func testAISandboxSheetLocalOnlyShowsWarningIconPreferencesAndAllowsLocalTransforms() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-localonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.localOnly.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var capturedInputs: [String] = []
        var openPreferencesCalls = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            aiAvailabilityProvider: { .unavailable(.unsupportedOS) },
            aiEnabledProvider: { true },
            launchAISandbox: { input, _, onComplete, _ in
                capturedInputs.append(input)
                onComplete("Local output: \(input)")
            },
            openAIPreferences: { openPreferencesCalls += 1 }
        )

        let views = descendants(of: controller.view)
        let aiRow = try XCTUnwrap(
            views.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        aiRow.performClick(nil)

        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.statusSymbolNameForTesting, "exclamationmark.triangle.fill")

        let sheetViews = descendants(of: sheet.view)
        let openPrefsBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.openPreferences")
            }
        )
        let transformBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        XCTAssertFalse(openPrefsBtn.isHidden, "Local-only AI readiness must keep Open AI Preferences visible")
        XCTAssertTrue(transformBtn.isEnabled, "Local-only AI readiness must still allow local sandbox transforms")

        transformBtn.performClick(nil)
        XCTAssertEqual(capturedInputs.count, 1)
        XCTAssertTrue(checklistStore.isAITransformCompleted)

        openPrefsBtn.performClick(nil)
        XCTAssertFalse(AISandboxSheet.isOpen)
        XCTAssertEqual(openPreferencesCalls, 1)
    }

    func testHomeChecklistCollapsesToCompletionSummaryAtFiveOfFiveWithShowStepsAndDismiss() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-checklist-complete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.complete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        checklistStore.markLiveExpansionCompleted()
        checklistStore.markCustomSnippetCreated()
        checklistStore.markSearchPaletteOpened()
        checklistStore.markAITransformCompleted()
        checklistStore.markSecretVaultConfigured()
        XCTAssertEqual(checklistStore.presentationState, .completedSummary)

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            notificationCenter: center
        )
        let loc = LocalizationManager.shared
        let collapsedViews = descendants(of: controller.view)
        let collapsedLabels = collapsedViews.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(collapsedLabels.contains(loc.s("home.checklist.progress", 5, 5)))
        XCTAssertTrue(collapsedLabels.contains(loc.s("home.checklist.completed.summary")))
        XCTAssertTrue(
            collapsedViews.compactMap { $0 as? HomeChecklistRowButton }.isEmpty,
            "At 5 of 5 complete, checklist rows must collapse behind the completion summary"
        )

        let toggleStepsButton = try XCTUnwrap(
            collapsedViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.toggleSteps")
            }
        )
        XCTAssertEqual(toggleStepsButton.title, loc.s("home.checklist.action.showSteps"))

        // Clicking Show Steps expands all 5 completed milestone rows.
        toggleStepsButton.performClick(nil)
        let expandedViews = descendants(of: controller.view)
        XCTAssertEqual(
            expandedViews.compactMap { $0 as? HomeChecklistRowButton }.count,
            OnboardingChecklistStore.totalMilestoneCount
        )
        XCTAssertEqual(toggleStepsButton.title, loc.s("home.checklist.action.hideSteps"))

        // Clicking Hide Steps collapses the rows again.
        toggleStepsButton.performClick(nil)
        XCTAssertTrue(descendants(of: controller.view).compactMap { $0 as? HomeChecklistRowButton }.isEmpty)
        XCTAssertEqual(toggleStepsButton.title, loc.s("home.checklist.action.showSteps"))

        // Dismiss hides the entire card permanently.
        let dismissButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("dismissChecklistTapped")
            }
        )
        dismissButton.performClick(nil)
        XCTAssertEqual(checklistStore.presentationState, .hidden)
        XCTAssertEqual(dismissButton.superview?.superview?.superview?.isHidden, true)
    }

    func testHomeChecklistCollapsesAtAllMilestonesCompleteWithShowStepsAndDismiss() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-checklist-complete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.complete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        checklistStore.markLiveExpansionCompleted(inSetup: true)
        checklistStore.markCustomSnippetCreated()
        checklistStore.markSearchPaletteOpened()
        checklistStore.markAITransformCompleted()
        checklistStore.markSecretVaultConfigured()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let loc = LocalizationManager.shared
        let collapsedViews = descendants(of: controller.view)
        let collapsedLabels = collapsedViews.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(collapsedLabels.contains(loc.s("home.checklist.progress", 5, 5)))
        XCTAssertTrue(collapsedLabels.contains(loc.s("home.checklist.completed.summary")))
        XCTAssertTrue(collapsedViews.compactMap { $0 as? HomeChecklistRowButton }.isEmpty)

        let toggleButton = try XCTUnwrap(
            collapsedViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.toggleSteps")
            }
        )
        XCTAssertEqual(toggleButton.title, loc.s("home.checklist.action.showSteps"))

        // Clicking Show Steps reveals all five completed checklist rows.
        toggleButton.performClick(nil)
        let expandedViews = descendants(of: controller.view)
        XCTAssertEqual(
            expandedViews.compactMap { $0 as? HomeChecklistRowButton }.count,
            OnboardingChecklistStore.totalMilestoneCount
        )
        let hideButton = try XCTUnwrap(
            expandedViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.toggleSteps")
            }
        )
        XCTAssertEqual(hideButton.title, loc.s("home.checklist.action.hideSteps"))

        // Clicking Hide Steps collapses the rows back into the compact summary.
        hideButton.performClick(nil)
        let recollapsedViews = descendants(of: controller.view)
        XCTAssertTrue(recollapsedViews.compactMap { $0 as? HomeChecklistRowButton }.isEmpty)

        // Dismiss hides the Getting Started card permanently.
        let dismissButton = try XCTUnwrap(
            recollapsedViews.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("dismissChecklistTapped")
            }
        )
        dismissButton.performClick(nil)
        XCTAssertTrue(checklistStore.isDismissed)
        XCTAssertEqual(dismissButton.superview?.superview?.superview?.isHidden, true)
    }

    func testHomeChecklistRowsExposeDistinctCompletionAccessibilityValues() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let previousLanguage = loc.language
        defer { loc.language = previousLanguage }
        loc.language = .en

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-checklist-a11y-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.a11y.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        // Custom snippet completion sets both subtitle and actionBadgeTitle to nil.
        checklistStore.markCustomSnippetCreated()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let rows = descendants(of: controller.view).compactMap { $0 as? HomeChecklistRowButton }
        XCTAssertEqual(rows.count, OnboardingChecklistStore.totalMilestoneCount)

        let completedRow = try XCTUnwrap(
            rows.first { $0.accessibilityLabel() == loc.s("home.checklist.step.createSnippet") }
        )
        let pendingRow = try XCTUnwrap(
            rows.first { $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.searchPalette") }
        )

        let completedValue = try XCTUnwrap(completedRow.accessibilityValue() as? String)
        let pendingValue = try XCTUnwrap(pendingRow.accessibilityValue() as? String)
        XCTAssertEqual(completedValue, loc.s("home.checklist.state.completed"))
        XCTAssertEqual(pendingValue, loc.s("home.checklist.state.pending"))
        XCTAssertNotEqual(completedValue, pendingValue)

        // Switching language and refreshing updates checklist accessibility values.
        loc.language = .ja
        controller.refresh()
        let japaneseRows = descendants(of: controller.view).compactMap { $0 as? HomeChecklistRowButton }
        let japaneseCompletedRow = try XCTUnwrap(
            japaneseRows.first { $0.accessibilityLabel() == loc.s("home.checklist.step.createSnippet") }
        )
        let japanesePendingRow = try XCTUnwrap(
            japaneseRows.first { $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.searchPalette") }
        )
        XCTAssertEqual(japaneseCompletedRow.accessibilityValue() as? String, loc.s("home.checklist.state.completed"))
        XCTAssertEqual(japanesePendingRow.accessibilityValue() as? String, loc.s("home.checklist.state.pending"))
    }

    func testHomeScratchFieldRetainsAccessibilityLabelWhenPopulatedAndAcrossLanguageSwitches() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let previousLanguage = loc.language
        defer { loc.language = previousLanguage }
        loc.language = .en

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-scratch-a11y-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let controller = HomeViewController(
            store: store,
            engine: try makeListeningEngine(),
            resumeTap: {},
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true }
        )

        let scratchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        let titleElement = try XCTUnwrap(scratchField.accessibilityTitleUIElement() as? NSTextField)
        XCTAssertEqual(titleElement.stringValue, loc.s("home.try.title"))
        XCTAssertEqual(scratchField.accessibilityLabel(), loc.s("home.try.title"))

        // Typing into the field clears the visible placeholder; VoiceOver must keep the label.
        scratchField.stringValue = "Expanded sample text"
        XCTAssertEqual(scratchField.accessibilityLabel(), loc.s("home.try.title"))

        // Switching language while Home is open refreshes both heading and accessibility label.
        loc.language = .ko
        controller.refresh()
        XCTAssertEqual(titleElement.stringValue, loc.s("home.try.title"))
        XCTAssertEqual(scratchField.accessibilityLabel(), loc.s("home.try.title"))
    }

    func testHomeConflictBannerStrengthensBorderAndAlphaUnderIncreaseContrast() throws {
        _ = NSApplication.shared
        // `refreshFromSystem` republishes a simulated snapshot left by another test, which would
        // ignore the override this test sets.
        ThemeEngine.shared.resetSimulation()
        let previousIncreaseContrast = DevTypeAccessibility.increaseContrastOverride
        defer {
            DevTypeAccessibility.increaseContrastOverride = previousIncreaseContrast
            ThemeEngine.shared.refreshFromSystem()
        }

        DevTypeAccessibility.increaseContrastOverride = false
        ThemeEngine.shared.refreshFromSystem()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-conflict-contrast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let first = SnippetModel(title: "One", triggerKeyword: ":dup", replacementText: "One")
        let second = SnippetModel(title: "Two", triggerKeyword: ":dup", replacementText: "Two")
        store.saveSnippets([first, second])

        let controller = HomeViewController(store: store)
        controller.refresh()

        let banner = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeConflictBannerView }.first
        )
        XCTAssertFalse(banner.isHidden)

        func alphaComponent(of cgColor: CGColor?) throws -> CGFloat {
            let color = try XCTUnwrap(cgColor)
            let nsColor = try XCTUnwrap(NSColor(cgColor: color))
            let srgb = try XCTUnwrap(nsColor.usingColorSpace(.sRGB))
            return srgb.alphaComponent
        }

        let standardBorderWidth = try XCTUnwrap(banner.layer?.borderWidth)
        let standardBorderAlpha = try alphaComponent(of: banner.layer?.borderColor)
        let standardBackgroundAlpha = try alphaComponent(of: banner.layer?.backgroundColor)

        banner.primaryButton.onHoverChanged?(true)
        let standardHoveredBorderAlpha = try alphaComponent(of: banner.layer?.borderColor)
        let standardHoveredBackgroundAlpha = try alphaComponent(of: banner.layer?.backgroundColor)
        XCTAssertGreaterThan(standardHoveredBorderAlpha, standardBorderAlpha)
        XCTAssertGreaterThan(standardHoveredBackgroundAlpha, standardBackgroundAlpha)
        banner.primaryButton.onHoverChanged?(false)

        DevTypeAccessibility.increaseContrastOverride = true
        ThemeEngine.shared.refreshFromSystem()

        let highContrastBorderWidth = try XCTUnwrap(banner.layer?.borderWidth)
        let highContrastBorderAlpha = try alphaComponent(of: banner.layer?.borderColor)
        let highContrastBackgroundAlpha = try alphaComponent(of: banner.layer?.backgroundColor)

        XCTAssertGreaterThan(highContrastBorderWidth, standardBorderWidth)
        XCTAssertGreaterThan(highContrastBorderAlpha, standardBorderAlpha)
        XCTAssertGreaterThan(highContrastBackgroundAlpha, standardBackgroundAlpha)

        banner.primaryButton.onHoverChanged?(true)
        let highContrastHoveredBorderAlpha = try alphaComponent(of: banner.layer?.borderColor)
        let highContrastHoveredBackgroundAlpha = try alphaComponent(of: banner.layer?.backgroundColor)
        XCTAssertGreaterThan(highContrastHoveredBorderAlpha, highContrastBorderAlpha)
        XCTAssertGreaterThan(highContrastHoveredBorderAlpha, standardHoveredBorderAlpha)
        XCTAssertGreaterThan(highContrastHoveredBackgroundAlpha, highContrastBackgroundAlpha)
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 10)
    }
}
