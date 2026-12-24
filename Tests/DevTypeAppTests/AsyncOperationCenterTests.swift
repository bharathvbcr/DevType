import AppKit
@testable import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AsyncOperationCenterTests: XCTestCase {

    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        DevTypeAlert.scrollablePresenterOverride = nil
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    // MARK: - Coordinator core behavior

    func testSingleFlightGuardsPerKindWhileAllowingDistinctKindsConcurrently() throws {
        let center = AsyncOperationCenter()

        let firstWhisper = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Local Whisper model",
                progress: .determinate(0.1),
                blocksPreferencesLocalization: true
            )
        )
        let duplicateWhisper = center.begin(
            kind: .whisperModelDownload,
            title: "Local Whisper model (duplicate)",
            progress: .determinate(0.2)
        )
        XCTAssertNil(duplicateWhisper, "Single-flight must reject a duplicate operation of the same kind.")

        let updateID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Checking for Updates…",
                progress: .indeterminate
            )
        )

        XCTAssertEqual(center.operations.count, 2)
        XCTAssertTrue(center.isRunning(.whisperModelDownload))
        XCTAssertTrue(center.isRunning(.updateCheck))
        XCTAssertTrue(center.hasPreferencesLocalizationBlockingOperation)

        center.finish(id: firstWhisper)
        XCTAssertFalse(center.isRunning(.whisperModelDownload))
        XCTAssertTrue(center.isRunning(.updateCheck))
        XCTAssertFalse(center.hasPreferencesLocalizationBlockingOperation)

        center.finish(id: updateID)
        XCTAssertFalse(center.hasActiveOperations)
    }

    func testProgressClampingAndObserverUpdates() throws {
        let center = AsyncOperationCenter()
        var snapshots: [[AsyncOperation]] = []
        let token = center.addObserver(deliverInitial: true) { ops in
            snapshots.append(ops)
        }
        defer { center.removeObserver(token) }

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertTrue(snapshots[0].isEmpty)

        let opID = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Local Whisper model",
                detail: "Downloading…",
                progress: .determinate(-0.5)
            )
        )
        XCTAssertEqual(center.operation(ofKind: .whisperModelDownload)?.progress, .determinate(0))

        center.updateProgress(id: opID, progress: .determinate(1.75), detail: "Downloading… 100%")
        XCTAssertEqual(center.operation(ofKind: .whisperModelDownload)?.progress, .determinate(1))
        XCTAssertEqual(center.operation(ofKind: .whisperModelDownload)?.detail, "Downloading… 100%")

        center.updateProgress(id: opID, progress: .determinate(.nan))
        XCTAssertEqual(center.operation(ofKind: .whisperModelDownload)?.progress, .determinate(0))

        center.updateProgress(id: opID, progress: .indeterminate)
        XCTAssertEqual(center.operation(ofKind: .whisperModelDownload)?.progress, .indeterminate)

        center.finish(id: opID)
        XCTAssertTrue(center.operations.isEmpty)
        XCTAssertGreaterThanOrEqual(snapshots.count, 6)
    }

    // MARK: - Direct AI transform cancellation

    func testDirectAsyncAITransformCancellationDiscardsHandleAndReleasesSuspension() {
        let center = AsyncOperationCenter()
        let reason = "AsyncOperationCenterTests.directAI"
        let suspension = EventTapEngine.shared.suspendMatching(reason: reason)
        defer { suspension.release() }

        XCTAssertTrue(
            EventTapEngine.shared.matchingSuspensionOwners().contains { $0.reason == reason },
            "Precondition: matching suspension should be active."
        )

        let discardExpectation = expectation(description: "AITransformDiscardHandle.discard() invoked")
        var injected = false

        AITransformFlow.runDirectAsync(
            input: "hello world",
            kind: .proofread,
            sourceApp: nil,
            suspension: suspension,
            loc: .shared,
            operationCenter: center,
            startTransform: { _ in
                AITransformDiscardHandle.unattached {
                    discardExpectation.fulfill()
                }
            },
            onInject: { _, _ in
                injected = true
            }
        )

        XCTAssertTrue(center.isRunning(.aiTransform))
        let op = center.operation(ofKind: .aiTransform)
        XCTAssertEqual(op?.showsInFloatingHUD, true)
        XCTAssertEqual(op?.isCancellable, true)

        XCTAssertTrue(center.cancel(kind: .aiTransform))
        XCTAssertFalse(center.isRunning(.aiTransform))
        XCTAssertFalse(
            EventTapEngine.shared.matchingSuspensionOwners().contains { $0.reason == reason },
            "Cancelling a direct async AI transform must immediately release MatchingSuspension."
        )
        XCTAssertFalse(injected)

        wait(for: [discardExpectation], timeout: 10)
    }

    func testDirectAsyncAITransformCompletionClearsOperationAndInjectsResult() {
        let center = AsyncOperationCenter()
        let reason = "AsyncOperationCenterTests.directAIComplete"
        let suspension = EventTapEngine.shared.suspendMatching(reason: reason)
        defer { suspension.release() }

        var capturedCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?
        var injectedText: String?

        AITransformFlow.runDirectAsync(
            input: "teh",
            kind: .proofread,
            sourceApp: nil,
            suspension: suspension,
            loc: .shared,
            operationCenter: center,
            startTransform: { completion in
                capturedCompletion = completion
                return AITransformDiscardHandle.unattached()
            },
            onInject: { text, _ in
                injectedText = text
            }
        )

        XCTAssertTrue(center.isRunning(.aiTransform))
        capturedCompletion?(.success("the"))

        let finished = expectation(description: "operation cleared on main actor")
        DispatchQueue.main.async {
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)

        XCTAssertEqual(injectedText, "the")
        XCTAssertFalse(center.isRunning(.aiTransform))
        XCTAssertFalse(
            EventTapEngine.shared.matchingSuspensionOwners().contains { $0.reason == reason }
        )
    }

    // MARK: - Coordinator-owned Whisper & Apple Speech tasks

    func testCoordinatorOwnedWhisperDownloadUpdatesProgressAndCancelsCleanly() async {
        let center = AsyncOperationCenter()
        var alertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertShown = true
        }

        let started = expectation(description: "downloader started")
        let cancelled = expectation(description: "downloader task cancelled")

        let opID = center.startWhisperModelDownload(
            alertWindowProvider: { nil },
            download: { onProgress in
                await MainActor.run { onProgress(0.42) }
                started.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelled.fulfill()
                    return .failure(.cancelled)
                }
                return .success(URL(fileURLWithPath: "/dev/null"))
            }
        )
        XCTAssertNotNil(opID)
        await fulfillment(of: [started], timeout: 10)

        XCTAssertTrue(center.isRunning(.whisperModelDownload))
        XCTAssertTrue(center.hasPreferencesLocalizationBlockingOperation)
        XCTAssertEqual(
            center.operation(ofKind: .whisperModelDownload)?.progress,
            .determinate(0.42)
        )

        XCTAssertTrue(center.cancel(kind: .whisperModelDownload))
        await fulfillment(of: [cancelled], timeout: 10)

        XCTAssertFalse(center.isRunning(.whisperModelDownload))
        XCTAssertFalse(center.hasPreferencesLocalizationBlockingOperation)
        XCTAssertFalse(alertShown, "User cancellation must not present a failure alert.")
    }

    func testCoordinatorOwnedAppleSpeechInstallCancelsSilentlyWhenUserCancels() async {
        let center = AsyncOperationCenter()
        var alertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertShown = true
        }

        let started = expectation(description: "installer started")
        let cancelled = expectation(description: "installer task cancelled")

        let opID = center.startAppleSpeechAssetInstall(
            locale: Locale(identifier: "en_US"),
            alertWindowProvider: { nil },
            install: {
                started.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelled.fulfill()
                    throw error
                }
            }
        )
        XCTAssertNotNil(opID)
        await fulfillment(of: [started], timeout: 10)

        XCTAssertTrue(center.isRunning(.appleSpeechInstall))
        XCTAssertTrue(center.hasPreferencesLocalizationBlockingOperation)
        XCTAssertEqual(
            center.operation(ofKind: .appleSpeechInstall)?.progress,
            .indeterminate
        )

        XCTAssertTrue(center.cancel(kind: .appleSpeechInstall))
        await fulfillment(of: [cancelled], timeout: 10)

        XCTAssertFalse(center.isRunning(.appleSpeechInstall))
        XCTAssertFalse(alertShown, "User cancellation of Apple Speech install must not show a failure alert.")
    }

    func testCoordinatorOwnedAppleSpeechInstallReportsUnexpectedDependencyCancellation() async {
        let center = AsyncOperationCenter()
        let alerted = expectation(description: "dependency CancellationError reported")
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alerted.fulfill()
        }

        let opID = center.startAppleSpeechAssetInstall(
            locale: Locale(identifier: "en_US"),
            alertWindowProvider: { nil },
            install: {
                throw CancellationError()
            }
        )
        XCTAssertNotNil(opID)
        await fulfillment(of: [alerted], timeout: 10)
        XCTAssertFalse(center.isRunning(.appleSpeechInstall))
    }

    // MARK: - Manual update check busy state & silent automatic check

    func testManualUpdateCheckDisablesPreferencesButtonAndReenablesOnCompletion() async {
        let center = AsyncOperationCenter()
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in }

        let general = GeneralPreferencesViewController(operationCenter: center)
        _ = general.view
        let button = try? XCTUnwrap(general.checkNowButtonForTesting)
        XCTAssertNotNil(button)
        XCTAssertEqual(button?.isEnabled, true)

        let releaseCheck = AsyncGate()
        let checkStarted = expectation(description: "manual check started")

        UpdateFlow.checkManually(window: nil, operationCenter: center) {
            checkStarted.fulfill()
            await releaseCheck.wait()
            return .upToDate(current: AppVersion("1.0.0")!, latest: AppVersion("1.0.0")!)
        }

        await fulfillment(of: [checkStarted], timeout: 10)
        XCTAssertTrue(center.isRunning(.updateCheck))
        XCTAssertEqual(button?.isEnabled, false)
        XCTAssertEqual(button?.title, LocalizationManager.shared.s("prefs.general.updates.checking"))

        // Second call while active is rejected by single-flight.
        var duplicateRan = false
        UpdateFlow.checkManually(window: nil, operationCenter: center) {
            duplicateRan = true
            return .upToDate(current: AppVersion("1.0.0")!, latest: AppVersion("1.0.0")!)
        }
        XCTAssertFalse(duplicateRan)

        await releaseCheck.open()
        let completed = expectation(description: "manual check finished")
        let token = center.addObserver(deliverInitial: true) { ops in
            if !ops.contains(where: { $0.kind == .updateCheck }) {
                completed.fulfill()
            }
        }
        defer { center.removeObserver(token) }
        await fulfillment(of: [completed], timeout: 10)

        XCTAssertEqual(button?.isEnabled, true)
        XCTAssertEqual(button?.title, LocalizationManager.shared.s("prefs.general.updates.checkNow"))
    }

    func testAutomaticUpdateCheckStaysSilentAndDoesNotEnterOperationCenter() {
        let original = UpdatePreferences.automaticCheckEnabled
        defer { UpdatePreferences.automaticCheckEnabled = original }

        let sharedWasRunning = AsyncOperationCenter.shared.isRunning(.updateCheck)
        UpdatePreferences.automaticCheckEnabled = true
        UpdateFlow.checkAutomaticallyIfDue()

        XCTAssertEqual(
            AsyncOperationCenter.shared.isRunning(.updateCheck),
            sharedWasRunning,
            "Automatic background update checks must never register in AsyncOperationCenter or the floating HUD."
        )
    }

    // MARK: - Preferences AsyncProgressRowView reattachment & localization blocking

    func testAsyncProgressRowReattachesToRunningOperationAfterRecreation() throws {
        let center = AsyncOperationCenter()
        let opID = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Local Whisper model",
                detail: "Downloading… 55%",
                progress: .determinate(0.55),
                blocksPreferencesLocalization: true,
                onCancel: {}
            )
        )

        // Simulate reopening Preferences by instantiating a brand new AsyncProgressRowView.
        let row = AsyncProgressRowView(
            operationCenter: center,
            kind: .whisperModelDownload,
            caption: LocalizationManager.shared.s("activity.ops.continuesInMenuBar")
        )
        XCTAssertFalse(row.isHidden, "A newly created row must immediately attach to an active operation.")
        XCTAssertEqual(row.displayedOperation?.id, opID)
        XCTAssertEqual(row.displayedOperation?.progress, .determinate(0.55))

        center.finish(id: opID)
        XCTAssertTrue(row.isHidden, "Row must hide once the operation finishes.")
        XCTAssertNil(row.displayedOperation)
    }

    func testVoicePreferencesLocalizationBlockingQueriesOperationCenterAndPreservesDownloadsOnClose() throws {
        let center = AsyncOperationCenter()
        let voice = VoicePreferencesViewController(operationCenter: center)
        XCTAssertFalse(voice.blocksLocalizationReplacement)

        let opID = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Local Whisper model",
                progress: .determinate(0.3),
                blocksPreferencesLocalization: true,
                onCancel: {}
            )
        )
        XCTAssertTrue(voice.blocksLocalizationReplacement)

        // Closing Preferences calls retireLiveOperations(), which must NOT cancel coordinator-owned downloads.
        voice.retireLiveOperations()
        XCTAssertTrue(center.isRunning(.whisperModelDownload))
        XCTAssertTrue(voice.blocksLocalizationReplacement)

        center.finish(id: opID)
        XCTAssertFalse(voice.blocksLocalizationReplacement)
    }

    func testSnippetsBackupRestoreShowsInlineProgressDisablesButtonAndBlocksLocalization() async throws {
        let center = AsyncOperationCenter()
        let snippets = SnippetsPreferencesViewController(operationCenter: center)
        let host = PreferencesViewController(hotkeyManager: nil, operationCenter: center)
        _ = snippets.view

        let restoreButton = try XCTUnwrap(snippets.restoreBackupButton)
        XCTAssertTrue(snippets.restoreProgressRow.isHidden)
        XCTAssertTrue(restoreButton.isEnabled)
        XCTAssertFalse(host.blocksLocalizationReplacement)

        // Phase 1: Backup enumeration.
        let enumGate = DispatchSemaphore(value: 0)
        let enumFinished = expectation(description: "backup enumeration finished")
        var duplicateRan = false

        snippets.enumerateBackupsForRestore(
            enumerate: {
                enumGate.wait()
                return []
            },
            onLoaded: { _ in
                enumFinished.fulfill()
            }
        )

        XCTAssertTrue(center.isRunning(.libraryBackupRestore))
        XCTAssertTrue(center.foregroundOperations.isEmpty, "Backup restore must not appear in floating HUD.")
        XCTAssertTrue(host.blocksLocalizationReplacement)
        XCTAssertFalse(snippets.restoreProgressRow.isHidden)
        XCTAssertFalse(restoreButton.isEnabled)

        // Single-flight rejects concurrent backup enumeration.
        snippets.enumerateBackupsForRestore(
            enumerate: {
                duplicateRan = true
                return []
            },
            onLoaded: { _ in }
        )

        enumGate.signal()
        await fulfillment(of: [enumFinished], timeout: 5)

        XCTAssertFalse(duplicateRan)
        XCTAssertFalse(center.isRunning(.libraryBackupRestore))
        XCTAssertTrue(snippets.restoreProgressRow.isHidden)
        XCTAssertTrue(restoreButton.isEnabled)
        XCTAssertFalse(host.blocksLocalizationReplacement)

        // Phase 2: Library restoration.
        let restoreGate = DispatchSemaphore(value: 0)
        let restoreFinished = expectation(description: "backup restore finished")
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/test-backup.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 1
        )

        snippets.performBackupRestore(
            backup,
            presentAlerts: false,
            runner: {
                restoreGate.wait()
                return SnippetStore.RestoreResult(outcome: .saved, preRestoreBackupURL: nil)
            },
            onFinished: { _ in
                restoreFinished.fulfill()
            }
        )

        XCTAssertTrue(center.isRunning(.libraryBackupRestore))
        XCTAssertTrue(host.blocksLocalizationReplacement)
        XCTAssertFalse(snippets.restoreProgressRow.isHidden)
        XCTAssertFalse(restoreButton.isEnabled)

        restoreGate.signal()
        await fulfillment(of: [restoreFinished], timeout: 5)

        XCTAssertFalse(center.isRunning(.libraryBackupRestore))
        XCTAssertTrue(snippets.restoreProgressRow.isHidden)
        XCTAssertTrue(restoreButton.isEnabled)
        XCTAssertFalse(host.blocksLocalizationReplacement)
    }

    func testAdvancedSecretStorageRepairRunsOffMainThreadWithInlineProgressAndLocalizationBlock() async throws {
        let center = AsyncOperationCenter()
        let advanced = AdvancedPreferencesViewController(operationCenter: center)
        let host = PreferencesViewController(hotkeyManager: nil, operationCenter: center)
        _ = advanced.view

        let repairButton = try XCTUnwrap(advanced.repairSecretStorageButton)
        XCTAssertTrue(advanced.repairProgressRow.isHidden)
        XCTAssertTrue(repairButton.isEnabled)
        XCTAssertFalse(host.blocksLocalizationReplacement)

        let gate = DispatchSemaphore(value: 0)
        let finished = expectation(description: "secret storage repair finished")
        var ranOnMainThread = true

        advanced.performSecretStorageRepair(
            runner: {
                ranOnMainThread = Thread.isMainThread
                gate.wait()
                return SecretMigrationSummary(migrated: 2, needsUser: 0, failed: 0)
            },
            onFinished: { _ in
                finished.fulfill()
            }
        )

        XCTAssertTrue(center.isRunning(.secretStorageRepair))
        XCTAssertTrue(center.foregroundOperations.isEmpty, "Secret storage repair must not appear in floating HUD.")
        XCTAssertTrue(host.blocksLocalizationReplacement)
        XCTAssertFalse(advanced.repairProgressRow.isHidden)
        XCTAssertFalse(repairButton.isEnabled)

        gate.signal()
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertFalse(ranOnMainThread, "Secret storage repair must execute off the main thread.")
        XCTAssertFalse(center.isRunning(.secretStorageRepair))
        XCTAssertTrue(advanced.repairProgressRow.isHidden)
        XCTAssertTrue(repairButton.isEnabled)
        XCTAssertFalse(host.blocksLocalizationReplacement)
        let result = LocalizationManager.shared.s("prefs.advanced.secretRepair.result", "2")

        // The repair starts a vault probe. A healthy answer must not erase the result.
        VaultHealthMonitor.shared.applySnapshotForTesting(.healthy)
        XCTAssertEqual(advanced.maintenanceStatus.stringValue, result)

        // A problem replaces it, and once that clears the pane shows its standing state.
        VaultHealthMonitor.shared.applySnapshotForTesting(VaultHealthSnapshot(pendingLegacyAccountCount: 3))
        XCTAssertEqual(
            advanced.maintenanceStatus.stringValue,
            LocalizationManager.shared.s("vault.banner.pendingLegacy", "3")
        )
        VaultHealthMonitor.shared.applySnapshotForTesting(.healthy)
        XCTAssertEqual(
            advanced.maintenanceStatus.stringValue,
            LocalizationManager.shared.s("prefs.advanced.secretCleanup.none")
        )
    }

    // MARK: - ActivityStatusHUDPanel non-activating contract

    func testActivityStatusHUDPanelIsNonActivatingAndFiltersToForegroundOperations() throws {
        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)

        XCTAssertFalse(panel.canBecomeKey, "ActivityStatusHUDPanel must never steal key focus.")
        XCTAssertFalse(panel.canBecomeMain, "ActivityStatusHUDPanel must never become main window.")
        XCTAssertEqual(panel.level, .statusBar)
        XCTAssertTrue(panel.renderedOperations.isEmpty)

        // Background-only operation must not appear in HUD.
        let hiddenID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Silent",
                showsInFloatingHUD: false
            )
        )
        XCTAssertTrue(panel.renderedOperations.isEmpty)

        // Foreground operation appears in HUD.
        let visibleID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Fix Grammar…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        XCTAssertEqual(panel.renderedOperations.map(\.id), [visibleID])

        center.finish(id: visibleID)
        center.finish(id: hiddenID)
        XCTAssertTrue(panel.renderedOperations.isEmpty)
        panel.orderOut(nil)
    }

    func testAsyncProgressBarViewExposesProgressIndicatorAccessibility() {
        let bar = AsyncProgressBarView(frame: NSRect(x: 0, y: 0, width: 200, height: 5))
        XCTAssertTrue(bar.isAccessibilityElement())
        XCTAssertEqual(bar.accessibilityRole(), .progressIndicator)
        XCTAssertEqual(bar.accessibilityMinValue() as? Double, 0.0)
        XCTAssertEqual(bar.accessibilityMaxValue() as? Double, 1.0)
        XCTAssertEqual(bar.accessibilityValue() as? Double ?? -1, 0.0, accuracy: 0.001)

        bar.fraction = 0.65
        XCTAssertEqual(bar.accessibilityValue() as? Double ?? -1, 0.65, accuracy: 0.001)

        bar.fraction = 1.5
        XCTAssertEqual(bar.accessibilityValue() as? Double ?? -1, 1.0, accuracy: 0.001)
    }

    func testActivityStatusHUDPanelEscapeCancelsTopmostOperationWithoutBecomingKey() throws {
        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)
        defer { panel.orderOut(nil) }

        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.hasActiveEscapeKeyMonitorForTesting)

        let nonCancellableID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Checking for Updates…",
                showsInFloatingHUD: true,
                onCancel: nil
            )
        )
        XCTAssertFalse(
            panel.hasActiveEscapeKeyMonitorForTesting,
            "Escape monitor must stay uninstalled when no rendered operation is cancellable."
        )

        var didCancel = false
        let cancellableID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: { didCancel = true }
            )
        )
        XCTAssertTrue(panel.hasActiveEscapeKeyMonitorForTesting)
        XCTAssertFalse(panel.canBecomeKey)

        let escapeEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )
        XCTAssertTrue(panel.handleKeyDownEvent(escapeEvent))
        XCTAssertTrue(didCancel)
        XCTAssertFalse(center.isRunning(.aiTransform))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(
            panel.hasActiveEscapeKeyMonitorForTesting,
            "Escape monitor must be removed immediately once no cancellable operations remain."
        )
        XCTAssertEqual(panel.renderedOperations.map(\.id), [nonCancellableID])
        XCTAssertNotEqual(nonCancellableID, cancellableID)

        center.finish(id: nonCancellableID)
        XCTAssertTrue(panel.renderedOperations.isEmpty)
        XCTAssertFalse(panel.hasActiveEscapeKeyMonitorForTesting)
    }

    // MARK: - Localization parity for all new keys

    func testActivityStatusHUDEscapeYieldsToAnyKeyDevTypeWindow() {
        // No key window (DevType in the background): the HUD may take Escape.
        XCTAssertTrue(ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: nil))
        // A DevType window is key (editor, sheet, palette): Escape is that window's.
        let editor = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        editor.isReleasedWhenClosed = false
        XCTAssertFalse(
            ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: editor),
            "Escape in a key DevType window must not also cancel a background operation"
        )
        let hud = ActivityStatusHUDPanel(operationCenter: AsyncOperationCenter())
        XCTAssertTrue(ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: hud))
        hud.close()
    }

    func testActivityStatusHUDPanelReusesRowAndProgressBarAndLabelsIndicators() throws {
        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }

        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)
        defer { panel.orderOut(nil) }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .updateInstall,
                title: "Updating DevType…",
                detail: "Downloading…",
                progress: .determinate(0.2),
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )

        let contentView = try XCTUnwrap(panel.contentView)
        let initialBar = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? AsyncProgressBarView }.first
        )
        let initialRowView = try XCTUnwrap(initialBar.superview?.superview)
        XCTAssertEqual(initialBar.accessibilityLabel(), "Updating DevType…")
        XCTAssertEqual(initialBar.fraction, 0.2, accuracy: 0.001)

        center.updateProgress(
            id: opID,
            progress: .determinate(0.75),
            detail: "75%",
            title: "Installing DevType…"
        )

        let updatedBar = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? AsyncProgressBarView }.first
        )
        let updatedRowView = try XCTUnwrap(updatedBar.superview?.superview)
        XCTAssertTrue(initialBar === updatedBar, "HUD must reuse AsyncProgressBarView across progress updates.")
        XCTAssertTrue(initialRowView === updatedRowView, "HUD must reuse the same row view across updates.")
        XCTAssertEqual(updatedBar.accessibilityLabel(), "Installing DevType…")
        XCTAssertEqual(updatedBar.fraction, 0.75, accuracy: 0.001)

        // Switching to indeterminate exposes a spinner labeled with operation.title.
        center.updateProgress(
            id: opID,
            progress: .indeterminate,
            detail: "Verifying…",
            title: "Verifying Update…"
        )
        let spinner = try XCTUnwrap(
            descendants(of: contentView).compactMap { $0 as? NSProgressIndicator }.first
        )
        XCTAssertEqual(spinner.accessibilityLabel(), "Verifying Update…")
        XCTAssertTrue(
            descendants(of: contentView).compactMap { $0 as? AsyncProgressBarView }.isEmpty,
            "Determinate progress bar should be removed when operation becomes indeterminate."
        )

        center.finish(id: opID)
    }

    func testActivityStatusHUDPanelAnnouncesCompletionWithoutDuplicatingCancelOrFailure() throws {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announced: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announced.append(message)
        }

        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)
        defer { panel.orderOut(nil) }

        // 1. Normal completion announces start and completion.
        let completedID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Checking for Updates…",
                showsInFloatingHUD: true
            )
        )
        announced.removeAll()
        center.finish(id: completedID)
        XCTAssertEqual(
            announced,
            [LocalizationManager.shared.s("activity.ops.completed", "Checking for Updates…")]
        )

        // 2. Cancellation announces only cancellation (from AsyncOperationCenter.cancel), not completion.
        let cancelledID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        announced.removeAll()
        XCTAssertTrue(center.cancel(id: cancelledID))
        XCTAssertEqual(
            announced,
            [LocalizationManager.shared.s("activity.ops.cancelled", "Running Proofread…")]
        )

        // 3. Failure outcome suppresses HUD completion speech so caller error toasts/alerts own feedback.
        let failedID = try XCTUnwrap(
            center.begin(
                kind: .updateInstall,
                title: "Updating DevType…",
                showsInFloatingHUD: true
            )
        )
        announced.removeAll()
        center.finish(id: failedID, outcome: .failed)
        XCTAssertTrue(
            announced.isEmpty,
            "Failed operations must not emit a completion announcement from the HUD."
        )
    }

    func testAsyncActivityLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "activity.ops.header",
            "activity.ops.runningCount",
            "activity.ops.continuesInMenuBar",
            "activity.ops.cancelled",
            "activity.ops.completed",
            "activity.op.ai.running",
            "activity.op.whisper.title",
            "activity.op.whisper.downloading",
            "activity.op.whisper.progress",
            "activity.op.appleSpeech.title",
            "activity.op.appleSpeech.installing",
            "activity.op.updateCheck.title",
            "activity.op.updateCheck.detail",
            "menu.checkForUpdates.checking",
            "prefs.general.updates.checking",
            "ax.activity.hud.title",
            "ax.activity.cancel"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(
                    table[key],
                    "Missing localization key \"\(key)\" in \(language.rawValue)"
                )
            }
        }
    }
}

/// Simple async gate for deterministic single-flight testing.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let current = waiters
        waiters.removeAll()
        for continuation in current {
            continuation.resume()
        }
    }
}
