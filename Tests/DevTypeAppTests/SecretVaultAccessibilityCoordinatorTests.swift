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
}
