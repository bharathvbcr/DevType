import AppKit
import XCTest
import SourceTreeTestSupport
@testable import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class SecretVaultAccessibilityCoordinatorTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        SecretEditorSheet.dismiss()
        ToastPanel.dismiss()
    }

    override func tearDown() {
        SecretEditorSheet.dismiss()
        ToastPanel.dismiss()
        super.tearDown()
    }

    // MARK: - Generic toast announcement hook

    private final class StubToastObserver: ToastAnnouncementObserver {
        var suppressed: Set<String> = []
        var noted: [String] = []
        func shouldSuppressToastAnnouncement(_ spoken: String) -> Bool { suppressed.contains(spoken) }
        func noteToastAnnouncement(_ spoken: String) { noted.append(spoken) }
    }

    func testToastPanelDoesNotDependOnTheVaultCoordinator() throws {
        let toast = try SourceTree.text("Sources/DevTypeAppCore/ToastPanel.swift")
        XCTAssertFalse(
            toast.contains("SecretVaultAccessibilityCoordinator"),
            "The generic toast layer must reach feature coordinators only through ToastAnnouncementObserver"
        )
        XCTAssertTrue(
            ToastPanel.isAnnouncementObserverRegistered(SecretVaultAccessibilityCoordinator.shared),
            "The shared vault coordinator must join the toast announcement hook"
        )
    }

    func testToastAnnouncementHookLetsAnObserverVetoAndHearToastSpeech() {
        var spoken: [String] = []
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in spoken.append(message) }
        let observer = StubToastObserver()
        ToastPanel.addAnnouncementObserver(observer)
        ToastPanel.addAnnouncementObserver(observer)
        defer {
            ToastPanel.removeAnnouncementObserver(observer)
            DevTypeAccessibility.announcementObserverForTesting = previousObserver
        }

        observer.suppressed = ["Touch ID failed. Try again"]
        ToastPanel.show("Touch ID failed", detail: "Try again", preempt: true)
        XCTAssertFalse(spoken.contains("Touch ID failed. Try again"), "An observer that just spoke it vetoes the toast's speech")
        XCTAssertEqual(observer.noted, ["Touch ID failed. Try again"], "Registration is idempotent and every toast is reported once")

        ToastPanel.show("Copied", preempt: true)
        XCTAssertTrue(spoken.contains("Copied"), "Toasts nobody vetoes are still spoken")
        XCTAssertEqual(observer.noted.last, "Copied")

        ToastPanel.removeAnnouncementObserver(observer)
        XCTAssertFalse(ToastPanel.isAnnouncementObserverRegistered(observer))
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "SecretVaultAccessibilityCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return (defaults, suite)
    }

    private func makeStore(secrets: [SecretModel] = []) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: secrets)
        ).write(to: file)
        let (defaults, _) = try makeDefaults()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    // MARK: - Global lock / unlock & timer announcements

    func testCoordinatorAnnouncesUnlockAutoLockAndResignActiveInvalidateWithoutManagerWindow() throws {
        let (defaults, _) = try makeDefaults()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var pendingExpiry: (() -> Void)?
        var pendingDeferred: [(TimeInterval, () -> Void)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            clock: { now },
            announcementCoordinator: voCoordinator,
            scheduleExpiry: { _, block in
                pendingExpiry = block
                return { pendingExpiry = nil }
            },
            scheduleDeferred: { delay, block in
                pendingDeferred.append((delay, block))
                return {}
            }
        )
        _ = coordinator

        // 1. Unlocking triggers a deferred unlock announcement and arms the 30-second expiry timer.
        gate.authorize(reason: "copy secret") { _ in }
        XCTAssertNotNil(pendingExpiry)
        XCTAssertEqual(pendingDeferred.count, 1)
        pendingDeferred.removeFirst().1()
        XCTAssertEqual(
            announced.last?.0,
            LocalizationManager.shared.s("secrets.ax.vaultUnlocked", "\(Int(BiometricGate.reuseWindow))")
        )
        XCTAssertEqual(announced.last?.1, .medium)

        // 2. 30-second reuse-window expiration announces auto-lock.
        now = now.addingTimeInterval(BiometricGate.reuseWindow)
        pendingExpiry?()
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.ax.vaultLocked"))
        XCTAssertEqual(announced.last?.1, .medium)

        // 3. Re-unlocking and then invalidating (resign active) announces lock immediately.
        gate.authorize(reason: "copy secret again") { _ in }
        pendingDeferred.removeLast().1()
        gate.invalidate()
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.ax.vaultLocked"))

        // 4. Invalidating while already locked stays silent (no spurious lock announcement).
        let countBeforeRedundantInvalidate = announced.count
        gate.invalidate()
        XCTAssertEqual(announced.count, countBeforeRedundantInvalidate)
    }

    func testUnlockAnnouncementDefersPastCopyToastAndCancelsIfLockedEarly() throws {
        let (defaults, _) = try makeDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var scheduledDelays: [TimeInterval] = []
        var activeDeferred: (() -> Void)?
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            clock: { now },
            announcementCoordinator: voCoordinator,
            unlockCoalesceInterval: 0.25,
            postToastUnlockDelay: 1.5,
            scheduleExpiry: { _, _ in {} },
            scheduleDeferred: { delay, block in
                scheduledDelays.append(delay)
                activeDeferred = block
                return { activeDeferred = nil }
            }
        )

        // Unlock queues at 0.25s; a "Copied" toast immediately reschedules unlock to 1.5s.
        gate.authorize(reason: "copy secret") { _ in }
        XCTAssertEqual(scheduledDelays, [0.25])
        XCTAssertTrue(announced.isEmpty)

        coordinator.noteToastAnnouncement("Copied “Work login” — press ⌘V. Clipboard clears in 30 seconds.")
        XCTAssertEqual(scheduledDelays, [0.25, 1.5])
        XCTAssertTrue(announced.isEmpty, "Unlock must not interrupt the copy toast before the deferred timer fires")

        activeDeferred?()
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(
            announced.first?.0,
            LocalizationManager.shared.s("secrets.ax.vaultUnlocked", "\(Int(BiometricGate.reuseWindow))")
        )

        // If resign-active invalidates before the deferred unlock fires, unlock is cancelled and lock speaks.
        gate.invalidate()
        announced.removeAll()
        gate.authorize(reason: "copy another") { _ in }
        coordinator.noteToastAnnouncement("Copied “API token” — press ⌘V")
        gate.invalidate()
        activeDeferred?()
        XCTAssertEqual(announced.map(\.0), [LocalizationManager.shared.s("secrets.ax.vaultLocked")])
    }

    func testBiometricFailureAnnouncementDeduplicatesBidirectionallyAgainstToastPanel() throws {
        let (defaults, _) = try makeDefaults()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let gate = BiometricGate(authenticator: StubBiometricAuthenticator(), clock: { now }, defaults: defaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            clock: { now },
            announcementCoordinator: voCoordinator
        )

        let title = LocalizationManager.shared.s("secret.auth.failed")
        let detail = "Authentication failed."
        let composed = SecretVaultAccessibilityCoordinator.composeMessage(title, detail: detail)

        // Coordinator speaks first -> ToastPanel suppresses duplicate speech.
        coordinator.announceBiometricFailure(reason: detail)
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced.first?.0, composed)
        XCTAssertEqual(announced.first?.1, .high)
        XCTAssertTrue(coordinator.shouldSuppressToastAnnouncement(composed))

        // Toast speaks first -> coordinator suppresses duplicate speech.
        coordinator.reset(clearHistory: true)
        announced.removeAll()
        coordinator.noteToastAnnouncement(composed)
        coordinator.announceBiometricFailure(reason: detail)
        XCTAssertTrue(announced.isEmpty, "Coordinator must not repeat a biometric failure just spoken by ToastPanel")
    }

    // MARK: - Secret isolation contract

    func testCoordinatorEnforcesSecretIsolation() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SecretVaultAccessibilityCoordinator.swift")
        XCTAssertFalse(source.contains("SecretStore"), "Coordinator must never reference SecretStore")
        XCTAssertFalse(source.contains("SecretModel"), "Coordinator must never accept SecretModel")
        XCTAssertFalse(source.contains("SnippetModel"), "Coordinator must never accept SnippetModel")
    }

    // MARK: - SecretRowView, SecretManagerViewController, EmptyStateView, and focus relocation

    func testSecretRowViewHidesMaskBulletsAndChildSubviewsFromAccessibility() throws {
        let secret = SecretModel(title: "Staging DB", tags: ["db"])
        let store = try makeStore(secrets: [secret])
        let manager = SecretManagerViewController(store: store, onCopy: { _ in }, onRepair: {})
        _ = manager.view

        let table = manager.tableViewForTesting
        let rowView = try XCTUnwrap(manager.tableView(table, viewFor: table.tableColumns.first, row: 0))
        XCTAssertTrue(rowView.isAccessibilityElement())
        let label = try XCTUnwrap(rowView.accessibilityLabel())
        XCTAssertTrue(label.contains("Staging DB"))
        XCTAssertFalse(label.contains("•"), "Row accessibility label must never contain mask bullets")

        for child in descendants(rowView).dropFirst() {
            XCTAssertFalse(
                child.isAccessibilityElement(),
                "Child subviews (including maskLabel) must be hidden from VoiceOver"
            )
        }
    }

    func testSecretManagerExposesEmptyStateCTAAnnouncesStorageErrorsAndRelocatesClipboardFocus() throws {
        let secret = SecretModel(title: "Prod Token")
        let store = try makeStore(secrets: [secret])
        let clipboard = SecretClipboard()
        let board = NSPasteboard(name: NSPasteboard.Name("devtype.tests.vault.ax.clipboard.\(UUID())"))
        defer { board.releaseGlobally() }

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var coalesced: [() -> Void] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                coalesced.append(block)
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            announcementCoordinator: voCoordinator
        )

        // 1. EmptyStateView.ctaButton is read-only internal and in nextKeyView when empty.
        let emptyManager = SecretManagerViewController(
            store: try makeStore(),
            vaultAccessibilityCoordinator: coordinator,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = emptyManager.view
        XCTAssertFalse(emptyManager.emptyStateViewForTesting.isHidden)
        XCTAssertFalse(emptyManager.emptyStateViewForTesting.ctaButton.isHidden)
        XCTAssertTrue(
            emptyManager.tableViewForTesting.nextKeyView === emptyManager.emptyStateViewForTesting.ctaButton,
            "Visible EmptyStateView.ctaButton must be in SecretManagerViewController's nextKeyView chain"
        )

        // 2. Populated manager relocates focus off clearClipboardButton before hiding it.
        let manager = SecretManagerViewController(
            store: store,
            secretClipboard: clipboard,
            vaultAccessibilityCoordinator: coordinator,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // An NSWindow made with init releases itself on close() unless told otherwise, which
        // under ARC is an over-release that crashes the autorelease pool at the end of the test.
        window.isReleasedWhenClosed = false
        window.contentViewController = manager
        defer { window.close() }

        XCTAssertTrue(clipboard.copyResult(
            "synthetic-secret",
            pasteboard: board,
            broker: nil,
            schedule: { _, _ in }
        ).didCopy)
        XCTAssertFalse(manager.clearClipboardButtonForTesting.isHidden)
        XCTAssertTrue(window.makeFirstResponder(manager.clearClipboardButtonForTesting))
        XCTAssertTrue(window.firstResponder === manager.clearClipboardButtonForTesting)

        _ = clipboard.clearIfStillOurs(pasteboard: board)
        XCTAssertTrue(manager.clearClipboardButtonForTesting.isHidden)
        XCTAssertTrue(
            window.firstResponder === manager.tableViewForTesting
                || window.firstResponder === manager.firstActionButtonForTesting,
            "Focus must move off clearClipboardButton to table or first action button before hiding"
        )

        // 3. Search counts route through coordinator (coalesced).
        let search = try XCTUnwrap(descendants(manager.view).compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "Prod"
        search.sendAction(search.action, to: search.target)
        coalesced.last?()
        XCTAssertEqual(announced.last?.0, "1 result")

        // 4. Delete failure announces storage error immediately at high priority.
        let staleSecret = SecretModel(title: "Not In Store")
        let finished = expectation(description: "delete completed")
        manager.performDelete(of: staleSecret) { _ in finished.fulfill() }
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.save.failed"))
        XCTAssertEqual(announced.last?.1, .high)
    }

    // MARK: - SecretEditorSheet accessibility metadata, auth start, and focus restoration

    func testSecretEditorPanelTitleUnchangedHintRevealHelpAuthStartAndFocusRestoration() throws {
        let (defaults, _) = try makeDefaults()
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let secret = SecretModel(title: "Work VPN")
        let store = try makeStore(secrets: [secret])

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: voCoordinator
        )

        var pendingCompletion: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { host.close() }

        SecretEditorSheet.present(
            from: host,
            existing: secret,
            store: store,
            biometricGate: gate,
            defaults: defaults,
            vaultAccessibilityCoordinator: coordinator,
            revealStoredValue: { _, completion in
                pendingCompletion = completion
            }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SecretEditorKeyablePanel }.first
        )
        let editor = try XCTUnwrap(panel.contentViewController as? SecretEditorController)

        // 1. Panel title & accessibility title.
        let expectedTitle = LocalizationManager.shared.s("secrets.edit")
        XCTAssertEqual(panel.title, expectedTitle)
        XCTAssertEqual(panel.accessibilityTitle(), expectedTitle)

        // 2. valueField exposes unchangedHint via accessibilityHelp.
        XCTAssertEqual(
            editor.valueField.accessibilityHelp(),
            LocalizationManager.shared.s("secrets.value.keep")
        )

        // 3. revealButton exposes Touch ID help text.
        XCTAssertEqual(
            editor.revealButtonForTesting.accessibilityHelp(),
            LocalizationManager.shared.s("secrets.value.reveal.biometryHelp", "Touch ID")
        )

        // 4. authenticateThenReveal() announces auth start and restores focus to revealButton on cancel.
        _ = panel.makeFirstResponder(editor.nameField)
        editor.revealButtonForTesting.performClick(nil)
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.value.authenticating"))
        XCTAssertEqual(announced.last?.1, .medium)

        pendingCompletion?(.failure(.authenticationCancelled))
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            "Cancelling Touch ID must restore focus to revealButton"
        )

        // 5. Failing Touch ID announces error and restores focus to revealButton.
        _ = panel.makeFirstResponder(editor.nameField)
        editor.revealButtonForTesting.performClick(nil)
        pendingCompletion?(.failure(.authenticationFailed("Touch ID failed")))
        XCTAssertEqual(announced.last?.0, "Touch ID failed")
        XCTAssertEqual(announced.last?.1, .high)
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            "Biometric failure must restore focus to revealButton"
        )
    }

    func testFocusCheckpointCapturesWeaklyAndRestoresOnlyWhenEligible() {
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator())
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let targetButton = NSButton(title: "Show", target: nil, action: nil)
        let otherField = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let stack = NSStackView(views: [targetButton, otherField])
        window.contentView = stack
        XCTAssertTrue(window.makeFirstResponder(targetButton))

        let checkpoint = coordinator.captureFocusCheckpoint(for: targetButton)

        // Disabled target must not take focus.
        targetButton.isEnabled = false
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertFalse(checkpoint.restore())
        XCTAssertFalse(window.firstResponder === targetButton)

        // Re-enabled target skips restoration when shouldRestore is false.
        targetButton.isEnabled = true
        XCTAssertFalse(checkpoint.restore(if: false))
        XCTAssertFalse(window.firstResponder === targetButton)

        // Re-enabled and visible target restores focus when shouldRestore is true.
        XCTAssertTrue(checkpoint.restore(if: true))
        XCTAssertTrue(window.firstResponder === targetButton)

        // Hidden target must not take focus.
        targetButton.isHidden = true
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertFalse(checkpoint.restore())
        XCTAssertFalse(window.firstResponder === targetButton)

        // Weak capture must not retain window or control after deallocation.
        var weakCheckpoint: SecretVaultAccessibilityCoordinator.FocusCheckpoint?
        weak var weakWindow: NSWindow?
        weak var weakControl: NSButton?
        autoreleasepool {
            let ephemeralWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            ephemeralWindow.isReleasedWhenClosed = false
            let ephemeralButton = NSButton(title: "Reveal", target: nil, action: nil)
            ephemeralWindow.contentView?.addSubview(ephemeralButton)
            weakWindow = ephemeralWindow
            weakControl = ephemeralButton
            weakCheckpoint = coordinator.captureFocusCheckpoint(for: ephemeralButton)
            ephemeralWindow.close()
        }
        XCTAssertNil(weakWindow, "FocusCheckpoint must not retain host NSWindow")
        XCTAssertNil(weakControl, "FocusCheckpoint must not retain captured control")
        XCTAssertFalse(weakCheckpoint?.restore() ?? true)
    }

    func testAuthenticateThenRevealRestoresFocusAcrossAllOutcomesAndSkipsWhenSaving() throws {
        let (defaults, _) = try makeDefaults()
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let secret = SecretModel(title: "Deploy Key")
        let store = try makeStore(secrets: [secret])

        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { _, _, _ in },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let coordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: voCoordinator
        )

        var pendingCompletion: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        SecretEditorSheet.present(
            from: host,
            existing: secret,
            store: store,
            biometricGate: gate,
            defaults: defaults,
            vaultAccessibilityCoordinator: coordinator,
            revealStoredValue: { _, completion in
                pendingCompletion = completion
            }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SecretEditorKeyablePanel }.first
        )
        let editor = try XCTUnwrap(panel.contentViewController as? SecretEditorController)

        // 1. .success(.plainText) restores focus to revealButton.
        _ = panel.makeFirstResponder(editor.nameField)
        editor.revealButtonForTesting.performClick(nil)
        pendingCompletion?(.success(.plainText("fallback")))
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            ".success(.plainText) must restore focus to revealButton"
        )

        // 2. .failure(.authenticationCancelled) restores focus to revealButton.
        _ = panel.makeFirstResponder(editor.nameField)
        editor.revealButtonForTesting.performClick(nil)
        pendingCompletion?(.failure(.authenticationCancelled))
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            ".failure(.authenticationCancelled) must restore focus to revealButton"
        )

        // 3. .failure(.authenticationFailed) restores focus to revealButton.
        _ = panel.makeFirstResponder(editor.nameField)
        editor.revealButtonForTesting.performClick(nil)
        pendingCompletion?(.failure(.authenticationFailed("Locked out")))
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            ".failure(.authenticationFailed) must restore focus to revealButton"
        )

        // 4. .success(.secret) restores focus to revealButton even after auth displaced focus.
        _ = panel.makeFirstResponder(editor.revealButtonForTesting)
        editor.revealButtonForTesting.performClick(nil)
        XCTAssertFalse(
            panel.firstResponder === editor.revealButtonForTesting,
            "Disabling revealButton during authentication temporarily displaces focus"
        )
        pendingCompletion?(.success(.secret("synthetic-secret-value")))
        XCTAssertTrue(
            panel.firstResponder === editor.revealButtonForTesting,
            ".success(.secret) must restore focus to revealButton via FocusCheckpoint"
        )

        // 5. Skips focus restoration when isSaving is true while reveal completion arrives.
        SecretEditorSheet.dismiss()
        let savingStore = try makeStore(secrets: [secret])
        savingStore.mutationQueue.suspend()
        defer { savingStore.mutationQueue.resume() }

        pendingCompletion = nil
        SecretEditorSheet.present(
            from: host,
            existing: secret,
            store: savingStore,
            biometricGate: gate,
            defaults: defaults,
            vaultAccessibilityCoordinator: coordinator,
            revealStoredValue: { _, completion in
                pendingCompletion = completion
            }
        )
        let savingPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SecretEditorKeyablePanel }.first
        )
        let savingEditor = try XCTUnwrap(savingPanel.contentViewController as? SecretEditorController)

        _ = savingPanel.makeFirstResponder(savingEditor.revealButtonForTesting)
        savingEditor.revealButtonForTesting.performClick(nil)
        savingEditor.saveTapped()
        _ = savingPanel.makeFirstResponder(savingPanel)

        pendingCompletion?(.failure(.authenticationCancelled))
        XCTAssertFalse(
            savingPanel.firstResponder === savingEditor.revealButtonForTesting,
            "FocusCheckpoint must skip restoration when isSaving is true"
        )
    }

    // MARK: - ConcealableFieldPair focus preservation & caret transfer

    func testConcealableFieldPairPreservesExternalFocusAndTransfersOwnFocusWithCaret() {
        let pair = ConcealableFieldPair()
        let caption = DevTypeTheme.makeFieldCaption("Value")
        pair.bindAccessibility(label: "Value", titleUIElement: caption)
        XCTAssertEqual(pair.concealedField.accessibilityLabel(), "Value")
        XCTAssertEqual(pair.revealedField.accessibilityLabel(), "Value")

        let otherField = NSTextField()
        let stack = NSStackView(views: [otherField])
        pair.install(in: stack, at: 0)
        XCTAssertTrue(pair.concealedField.superview === stack)
        XCTAssertNil(pair.revealedField.superview)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = stack
        defer { window.close() }

        func isFocused(_ field: NSTextField) -> Bool {
            window.firstResponder === field || window.firstResponder === field.currentEditor()
        }

        // Swapping while another control holds focus must not hijack first responder.
        pair.stringValue = "synthetic-secret"
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertTrue(isFocused(otherField))

        XCTAssertTrue(pair.setRevealed(true, window: window))
        XCTAssertTrue(pair.isRevealed)
        XCTAssertTrue(pair.revealedField.superview === stack)
        XCTAssertNil(pair.concealedField.superview)
        XCTAssertEqual(pair.revealedField.stringValue, "synthetic-secret")
        XCTAssertEqual(pair.concealedField.stringValue, "")
        XCTAssertTrue(isFocused(otherField), "Revealing must not hijack focus from another field")

        XCTAssertTrue(pair.setRevealed(false, window: window))
        XCTAssertFalse(pair.isRevealed)
        XCTAssertTrue(pair.concealedField.superview === stack)
        XCTAssertNil(pair.revealedField.superview)
        XCTAssertEqual(pair.concealedField.stringValue, "synthetic-secret")
        XCTAssertEqual(pair.revealedField.stringValue, "")
        XCTAssertTrue(isFocused(otherField), "Concealing must not hijack focus from another field")

        // Swapping while the outgoing twin's field editor holds focus transfers focus and caret.
        XCTAssertTrue(window.makeFirstResponder(pair.concealedField))
        XCTAssertTrue(isFocused(pair.concealedField))
        if let concealedEditor = pair.concealedField.currentEditor() {
            concealedEditor.selectedRange = NSRange(location: 4, length: 0)
        }

        XCTAssertTrue(pair.setRevealed(true, window: window))
        XCTAssertTrue(isFocused(pair.revealedField), "Focus must transfer to incoming revealedField")
        if let revealedEditor = pair.revealedField.currentEditor() {
            XCTAssertEqual(revealedEditor.selectedRange, NSRange(location: 4, length: 0))
            revealedEditor.selectedRange = NSRange(location: 6, length: 0)
        }

        XCTAssertTrue(pair.setRevealed(false, window: window))
        XCTAssertTrue(isFocused(pair.concealedField), "Focus must transfer back to concealedField")
        if let concealedEditor = pair.concealedField.currentEditor() {
            XCTAssertEqual(concealedEditor.selectedRange, NSRange(location: 6, length: 0))
        }

        // clear() wipes both twins.
        pair.clear()
        XCTAssertEqual(pair.concealedField.stringValue, "")
        XCTAssertEqual(pair.revealedField.stringValue, "")
    }

    // MARK: - FormKeyablePanel.configureTitle(_:) and VaultPassphraseSheet titles

    func testFormKeyablePanelConfigureTitleAndVaultPassphraseSheetTitles() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }

        panel.configureTitle("Localized Panel Title")
        XCTAssertEqual(panel.title, "Localized Panel Title")
        XCTAssertEqual(panel.accessibilityTitle(), "Localized Panel Title")

        VaultPassphraseSheet.dismiss()
        defer { VaultPassphraseSheet.dismiss() }

        let createController = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .createNew(minimumLength: 8),
            onSubmit: { _, _ in },
            onCancel: {}
        ))
        let createPanel = try XCTUnwrap(createController.view.window as? VaultPassphraseKeyablePanel)
        let expectedCreateTitle = LocalizationManager.shared.s("secrets.vault.passphrase.new.title")
        XCTAssertEqual(createPanel.title, expectedCreateTitle)
        XCTAssertEqual(createPanel.accessibilityTitle(), expectedCreateTitle)
        VaultPassphraseSheet.dismiss()

        let unlockController = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            onSubmit: { _, _ in },
            onCancel: {}
        ))
        let unlockPanel = try XCTUnwrap(unlockController.view.window as? VaultPassphraseKeyablePanel)
        let expectedUnlockTitle = LocalizationManager.shared.s("secrets.vault.passphrase.enter.title")
        XCTAssertEqual(unlockPanel.title, expectedUnlockTitle)
        XCTAssertEqual(unlockPanel.accessibilityTitle(), expectedUnlockTitle)
    }

    // MARK: - SecretVaultOperationCoordinator busy announcements

    func testSecretVaultOperationCoordinatorAnnouncesTransitionsWithoutInitialObserverSpeech() throws {
        let store = try makeStore()
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.0,
            post: { message, priority, _ in
                announced.append((message, priority))
            }
        )
        let axCoordinator = SecretVaultAccessibilityCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            announcementCoordinator: voCoordinator
        )

        var completeBiometry: ((SecretPreferences.BiometryChangeResult) -> Void)?
        var exportStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?
        var exportFinish: (() -> Void)?
        var restoreFinish: (() -> Void)?
        var resetFinish: (() -> Void)?

        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            accessibilityCoordinator: axCoordinator,
            biometryRequester: { _, _, _, completion in
                completeBiometry = completion
            },
            exportHandler: { _, _, _, _, _, onStateChange, onFinished in
                exportStateChange = onStateChange
                exportFinish = onFinished
            },
            restoreHandler: { _, _, _, _, _, onFinished in
                restoreFinish = onFinished
            },
            resetHandler: { _, _, _, _, onFinished in
                resetFinish = onFinished
            }
        )

        // Initial observer registration must not announce.
        var observedStates: [SecretVaultOperationCoordinator.State] = []
        let token = coordinator.addStateObserver { observedStates.append($0) }
        defer { coordinator.removeStateObserver(token) }
        XCTAssertEqual(observedStates, [.idle])
        XCTAssertTrue(announced.isEmpty, "Initial observer registration must not post a VoiceOver announcement")

        // Biometry toggle: .idle -> .authorizing(.toggleBiometry) -> .idle
        XCTAssertTrue(coordinator.requestRequireBiometry(true))
        XCTAssertEqual(
            announced.map(\.0),
            [LocalizationManager.shared.s("secrets.vault.busy.authorizingBiometry")]
        )
        completeBiometry?(SecretPreferences.BiometryChangeResult(inForce: true, outcome: .authorized))
        XCTAssertEqual(announced.count, 1, "Returning to .idle must not announce")

        // Export: .idle -> .authorizing(.exportVault) -> .running(.exportVault) -> .idle
        XCTAssertTrue(coordinator.beginExport(from: nil))
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.vault.busy.authorizingExport"))
        exportStateChange?(.running(.exportVault))
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.vault.busy.exporting"))
        exportFinish?()
        XCTAssertEqual(announced.count, 3)

        // Restore: .idle -> .running(.restoreVault) -> .idle
        XCTAssertTrue(coordinator.beginRestore(from: nil))
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.vault.busy.restoring"))
        restoreFinish?()
        XCTAssertEqual(announced.count, 4)

        // Reset: .idle -> .running(.resetVault) -> .idle
        XCTAssertTrue(coordinator.beginReset(from: nil))
        XCTAssertEqual(announced.last?.0, LocalizationManager.shared.s("secrets.vault.busy.resetting"))
        resetFinish?()
        XCTAssertEqual(announced.count, 5)
    }
}
