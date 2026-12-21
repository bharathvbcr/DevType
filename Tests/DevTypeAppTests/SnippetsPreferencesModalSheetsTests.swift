import AppKit
import Carbon.HIToolbox
@testable import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetsPreferencesModalSheetsTests: XCTestCase {

    private var savedTextScaleOverride: CGFloat?
    private var savedLanguage: AppLanguage = .en
    private var savedAnnouncementObserver: ((String, NSAccessibilityPriorityLevel) -> Void)?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedTextScaleOverride = DevTypeAccessibility.textScaleOverride
        savedLanguage = LocalizationManager.shared.language
        savedAnnouncementObserver = DevTypeAccessibility.announcementObserverForTesting
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        RelocationProgressSheet.dismiss()
        BackupRestoreChooserSheet.dismiss()
        LibraryDiffReviewSheet.dismiss()
    }

    override func tearDown() {
        RelocationProgressSheet.dismiss()
        BackupRestoreChooserSheet.dismiss()
        LibraryDiffReviewSheet.dismiss()
        DevTypeAlert.presenterOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = savedAnnouncementObserver
        DevTypeAccessibility.textScaleOverride = savedTextScaleOverride
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: savedTextScaleOverride ?? 1.0))
        LocalizationManager.shared.language = savedLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeHostWindow() -> (window: NSWindow, anchorControl: NSButton) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let button = NSButton(title: "Host Anchor", target: nil, action: nil)
        button.frame = NSRect(x: 20, y: 20, width: 120, height: 32)
        content.addSubview(button)
        window.contentView = content
        window.makeFirstResponder(button)
        return (window, button)
    }

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    private func applyTextScale(_ scale: CGFloat) {
        DevTypeAccessibility.textScaleOverride = scale
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: scale))
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "SnippetsPreferencesModalSheetsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    private func makeStore(groups: [SnippetGroup]) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnippetsPrefsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: groups)).write(to: file)
        let defaults = try makeDefaults()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
    }

    // MARK: - 1. RelocationProgressSheet

    func testRelocationSheetPresentsViaPresenterLocksSingleInstanceLabelsSpinnerAnnouncesStagesAndRestoresFocus() throws {
        let loc = LocalizationManager.shared
        let (hostWindow, anchorControl) = makeHostWindow()
        defer { hostWindow.close() }

        var announced: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announced.append(message)
        }

        let initialStatus = loc.s("prefs.snippets.library.progress.preflight")
        let sheet = try XCTUnwrap(
            RelocationProgressSheet.present(
                from: hostWindow,
                title: loc.s("prefs.snippets.library.progress.title"),
                status: initialStatus,
                cancelTitle: loc.s("common.cancel"),
                loc: loc
            ) {}
        )
        XCTAssertTrue(RelocationProgressSheet.isOpen)
        XCTAssertNotNil(sheet.sheetWindow)

        // Single-instance lock prevents concurrent duplicate sheets.
        let duplicate = RelocationProgressSheet.present(
            from: hostWindow,
            title: loc.s("prefs.snippets.library.progress.title"),
            status: initialStatus,
            cancelTitle: loc.s("common.cancel"),
            loc: loc
        ) {}
        XCTAssertNil(duplicate)

        // Spinner has a localized accessibility label.
        XCTAssertEqual(
            sheet.spinner.accessibilityLabel(),
            loc.s("prefs.snippets.library.progress.spinnerAccessibility")
        )
        XCTAssertEqual(announced, [initialStatus])

        // Each distinct stage transition updates statusLabel and announces via DevTypeAccessibility.
        let materializing = loc.s("prefs.snippets.library.progress.materializing", 3, 5)
        let staging = loc.s("prefs.snippets.library.progress.stagingImages", 1, 2)
        let committing = loc.s("prefs.snippets.library.progress.committing")
        sheet.updateStatus(materializing)
        sheet.updateStatus(materializing)
        sheet.updateStatus(staging)
        sheet.updateStatus(committing)

        XCTAssertEqual(sheet.statusLabel.stringValue, committing)
        XCTAssertEqual(announced, [initialStatus, materializing, staging, committing])

        // Dismissing through ModalSheetPresenter restores host focus to the triggering control.
        hostWindow.makeFirstResponder(nil)
        sheet.dismiss()
        XCTAssertFalse(RelocationProgressSheet.isOpen)
        XCTAssertTrue(hostWindow.firstResponder === anchorControl)
    }

    func testRelocationSheetCancelsOnEscapeAndCommandPeriodIdempotently() throws {
        let loc = LocalizationManager.shared
        let (hostWindow, _) = makeHostWindow()
        defer { hostWindow.close() }

        // Escape cancellation
        var escapeCancelCount = 0
        let escapeSheet = try XCTUnwrap(
            RelocationProgressSheet.present(
                from: hostWindow,
                title: loc.s("prefs.snippets.library.progress.title"),
                status: loc.s("prefs.snippets.library.progress.preflight"),
                cancelTitle: loc.s("common.cancel"),
                loc: loc
            ) {
                escapeCancelCount += 1
            }
        )
        let escapeWindow = try XCTUnwrap(escapeSheet.sheetWindow)
        XCTAssertEqual(escapeSheet.cancelButton.keyEquivalent, "\u{1b}")
        XCTAssertTrue(
            escapeWindow.performKeyEquivalent(
                with: try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1b}")
            )
        )
        XCTAssertEqual(escapeCancelCount, 1)
        XCTAssertFalse(escapeSheet.cancelButton.isEnabled)
        // Repeat Escape does not double-invoke onCancel.
        XCTAssertTrue(
            escapeWindow.performKeyEquivalent(
                with: try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1b}")
            )
        )
        XCTAssertEqual(escapeCancelCount, 1)
        escapeSheet.dismiss()

        // Command-Period cancellation
        var cmdPeriodCancelCount = 0
        let cmdPeriodSheet = try XCTUnwrap(
            RelocationProgressSheet.present(
                from: hostWindow,
                title: loc.s("prefs.snippets.library.progress.title"),
                status: loc.s("prefs.snippets.library.progress.preflight"),
                cancelTitle: loc.s("common.cancel"),
                loc: loc
            ) {
                cmdPeriodCancelCount += 1
            }
        )
        let cmdPeriodWindow = try XCTUnwrap(cmdPeriodSheet.sheetWindow)
        XCTAssertTrue(
            cmdPeriodWindow.performKeyEquivalent(
                with: try keyEvent(
                    keyCode: UInt16(kVK_ANSI_Period),
                    characters: ".",
                    modifiers: [.command]
                )
            )
        )
        XCTAssertEqual(cmdPeriodCancelCount, 1)
        XCTAssertFalse(cmdPeriodSheet.cancelButton.isEnabled)
        cmdPeriodSheet.dismiss()
    }

    func testRelocationSheetExpandsUnderDynamicTypeWithoutOverlapOrClipping() throws {
        let loc = LocalizationManager.shared
        let (hostWindow, _) = makeHostWindow()
        defer { hostWindow.close() }

        let sheet = try XCTUnwrap(
            RelocationProgressSheet.present(
                from: hostWindow,
                title: loc.s("prefs.snippets.library.progress.title"),
                status: loc.s("prefs.snippets.library.progress.preflight"),
                cancelTitle: loc.s("common.cancel"),
                loc: loc
            ) {}
        )
        let sheetWindow = try XCTUnwrap(sheet.sheetWindow)
        let baseHeight = sheetWindow.contentRect(forFrameRect: sheetWindow.frame).height

        applyTextScale(1.5)
        sheet.updateStatus(
            "Downloading iCloud files (12 of 24 remaining) and preparing large image attachments for relocation…"
        )
        sheet.view.layoutSubtreeIfNeeded()

        let scaledHeight = sheetWindow.contentRect(forFrameRect: sheetWindow.frame).height
        XCTAssertGreaterThan(scaledHeight, baseHeight)
        XCTAssertFalse(
            sheet.statusLabel.frame.intersects(sheet.cancelButton.frame),
            "statusLabel must not overlap cancelButton under Dynamic Type"
        )
        XCTAssertGreaterThanOrEqual(
            sheet.statusLabel.frame.minY - sheet.cancelButton.frame.maxY,
            15.0,
            "Vertical clearance between statusLabel and cancelButton must be preserved"
        )
        XCTAssertTrue(sheet.view.bounds.contains(sheet.cancelButton.frame))
        XCTAssertTrue(sheet.view.bounds.contains(sheet.statusLabel.frame))
        sheet.dismiss()
    }

    // MARK: - 2. BackupRestoreChooserSheet

    func testBackupRestoreChooserLabelsPopupPreservesOrderingAndRestoresFocusOnEscape() throws {
        let loc = LocalizationManager.shared
        let (hostWindow, anchorControl) = makeHostWindow()
        defer { hostWindow.close() }

        let unreadable = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/corrupted.json"),
            createdAt: Date(timeIntervalSince1970: 1_791_547_200),
            kind: .corrupted,
            snippetCount: nil
        )
        let restorable = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/valid.json"),
            createdAt: Date(timeIntervalSince1970: 1_791_547_100),
            kind: .save,
            snippetCount: 4
        )
        let pane = SnippetsPreferencesViewController()

        var receivedActions: [BackupRestoreChooserSheet.Action] = []
        let sheet = try XCTUnwrap(
            BackupRestoreChooserSheet.present(
                from: hostWindow,
                backups: [unreadable, restorable],
                itemTitle: { pane.restoreItemTitle(for: $0) },
                loc: loc,
                onAction: { action in
                    receivedActions.append(action)
                }
            )
        )
        XCTAssertTrue(BackupRestoreChooserSheet.isOpen)

        // Single-instance lock rejects a concurrent restore chooser.
        let duplicate = BackupRestoreChooserSheet.present(
            from: hostWindow,
            backups: [unreadable, restorable],
            itemTitle: { pane.restoreItemTitle(for: $0) },
            loc: loc,
            onAction: { _ in }
        )
        XCTAssertNil(duplicate)

        // Localized accessibility label, ordering, disabled unreadable item, and default restorable selection.
        XCTAssertEqual(
            sheet.backupPopup.accessibilityLabel(),
            loc.s("prefs.snippets.restore.backupPopupAccessibility")
        )
        XCTAssertEqual(sheet.backupPopup.numberOfItems, 2)
        XCTAssertEqual(sheet.backupPopup.item(at: 0)?.isEnabled, false)
        XCTAssertEqual(sheet.backupPopup.item(at: 1)?.isEnabled, true)
        XCTAssertEqual(sheet.backupPopup.indexOfSelectedItem, 1)
        XCTAssertEqual(sheet.selectedBackup, restorable)
        XCTAssertTrue(sheet.confirmButton.isEnabled)

        // Dynamic Type scaling expands without overlap or clipping.
        let sheetWindow = try XCTUnwrap(sheet.sheetWindow)
        let baseHeight = sheetWindow.contentRect(forFrameRect: sheetWindow.frame).height
        applyTextScale(1.5)
        sheet.view.layoutSubtreeIfNeeded()
        let scaledHeight = sheetWindow.contentRect(forFrameRect: sheetWindow.frame).height
        XCTAssertGreaterThan(scaledHeight, baseHeight)
        XCTAssertFalse(sheet.backupPopup.frame.intersects(sheet.footerButtonBar.frame))
        XCTAssertTrue(sheet.view.bounds.contains(sheet.footerButtonBar.frame))

        // Escape dismisses via ModalSheetPresenter and restores focus to host anchor.
        hostWindow.makeFirstResponder(nil)
        XCTAssertTrue(
            sheetWindow.performKeyEquivalent(
                with: try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1b}")
            )
        )
        XCTAssertFalse(BackupRestoreChooserSheet.isOpen)
        XCTAssertEqual(receivedActions, [.cancel])
        XCTAssertTrue(hostWindow.firstResponder === anchorControl)
    }

    func testBackupRestoreChooserDismissesCleanlyBeforePresentingLibraryDiffReviewSheetAndSupportsReveal() throws {
        let loc = LocalizationManager.shared
        let (hostWindow, _) = makeHostWindow()
        defer { hostWindow.close() }

        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/valid-handoff.json"),
            createdAt: Date(timeIntervalSince1970: 1_791_547_100),
            kind: .save,
            snippetCount: 2
        )
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [])])
        let pane = SnippetsPreferencesViewController(store: store)
        pane.loadView()
        hostWindow.contentViewController = pane

        var chooserOpenDuringConfirm = true
        var confirmedBackup: SnippetStore.LibraryBackup?
        let sheet = try XCTUnwrap(
            pane.presentRestoreChooser(
                [backup],
                store: store,
                onConfirmBackup: { chosen in
                    chooserOpenDuringConfirm = BackupRestoreChooserSheet.isOpen
                    confirmedBackup = chosen
                    let diff = LibraryDiff.compute(
                        from: [SnippetGroup(name: "General", snippets: [])],
                        to: [
                            SnippetGroup(
                                name: "General",
                                snippets: [
                                    SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
                                ]
                            )
                        ]
                    )
                    LibraryDiffReviewSheet.present(
                        from: hostWindow,
                        mode: .backupRestore(backup: chosen),
                        diff: diff
                    ) { _ in }
                }
            )
        )
        sheet.confirmClicked()

        XCTAssertFalse(chooserOpenDuringConfirm, "Chooser must be dismissed before handoff callback runs")
        XCTAssertFalse(BackupRestoreChooserSheet.isOpen)
        XCTAssertEqual(confirmedBackup, backup)
        XCTAssertTrue(LibraryDiffReviewSheet.isOpen)
        LibraryDiffReviewSheet.dismiss()

        // Reveal action invokes reveal handler with store.libraryBackupDirectory and closes chooser.
        var revealedURL: URL?
        let revealSheet = try XCTUnwrap(
            pane.presentRestoreChooser(
                [backup],
                store: store,
                onRevealBackups: { url in
                    revealedURL = url
                }
            )
        )
        revealSheet.revealClicked()
        XCTAssertFalse(BackupRestoreChooserSheet.isOpen)
        XCTAssertEqual(revealedURL, store.libraryBackupDirectory)
        _ = loc
    }

    // MARK: - 3. Vault busy focus restoration

    func testVaultBusyStateCapturesAndRestoresFirstResponderAfterOperationCompletes() throws {
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [])])
        let defaults = try makeDefaults()
        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID")),
            defaults: defaults
        )

        var exportStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?
        var exportFinished: (() -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            biometricGate: gate,
            defaults: defaults,
            exportHandler: { _, _, _, _, _, onStateChange, onFinished in
                exportStateChange = onStateChange
                exportFinished = onFinished
            }
        )

        let pane = SnippetsPreferencesViewController(
            store: store,
            vaultCoordinator: coordinator,
            biometricGate: gate,
            defaults: defaults
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = pane
        _ = pane.view

        // Focus requireBiometrySwitch before busy starts.
        XCTAssertTrue(window.makeFirstResponder(pane.requireBiometrySwitchForTesting))
        XCTAssertTrue(window.firstResponder === pane.requireBiometrySwitchForTesting)

        XCTAssertTrue(coordinator.beginExport(from: nil))
        XCTAssertFalse(pane.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertFalse(window.firstResponder === pane.requireBiometrySwitchForTesting)

        // Intermediate busy state transition must not overwrite the saved responder.
        exportStateChange?(.running(.exportVault))
        XCTAssertFalse(pane.requireBiometrySwitchForTesting.isEnabled)

        // Returning to idle re-enables the switch and restores focus to it.
        exportFinished?()
        XCTAssertTrue(pane.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertTrue(
            window.firstResponder === pane.requireBiometrySwitchForTesting,
            "Focus must return to the triggering vault control when busy state ends"
        )
    }

    // MARK: - 4. Conflict rescan VoiceOver announcements

    func testRescanConflictsAnnouncesZeroAndNonZeroOutcomesWhileReloadStaysSilent() throws {
        let loc = LocalizationManager.shared
        var announced: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announced.append(message)
        }

        // Clean library: reload() stays silent, rescanConflicts() announces no conflicts.
        let cleanStore = try makeStore(
            groups: [
                SnippetGroup(
                    name: "General",
                    snippets: [
                        SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "A"),
                        SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "B")
                    ]
                )
            ]
        )
        let cleanPane = SnippetsPreferencesViewController(store: cleanStore)
        _ = cleanPane.view
        cleanPane.reload()
        XCTAssertTrue(announced.isEmpty, "Background reload() must not emit unsolicited rescan announcements")

        cleanPane.rescanConflicts()
        XCTAssertEqual(announced, [loc.s("prefs.snippets.conflicts.none")])
        XCTAssertEqual(cleanPane.conflictsLabelForTesting.stringValue, loc.s("prefs.snippets.conflicts.none"))

        // Conflicting library: rescanConflicts() announces the conflict count.
        announced.removeAll()
        let conflictStore = try makeStore(
            groups: [
                SnippetGroup(
                    name: "General",
                    snippets: [
                        SnippetModel(title: "Dup 1", triggerKeyword: ":dup", replacementText: "One"),
                        SnippetModel(title: "Dup 2", triggerKeyword: ":dup", replacementText: "Two")
                    ]
                )
            ]
        )
        let conflictPane = SnippetsPreferencesViewController(store: conflictStore)
        _ = conflictPane.view
        conflictPane.rescanConflicts()
        XCTAssertEqual(announced, [loc.p("prefs.snippets.conflicts.found", count: 1, 1)])
    }
}
