import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AccessibleWindowControllerAndFocusAuditTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
    }

    override func tearDown() {
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        ToastPanel.dismiss()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private final class SampleAccessibleWindowController: AccessibleWindowController {
        let firstField = NSTextField(string: "Initial")
        let middleButton = NSButton(title: "Middle", target: nil, action: nil)
        let trailingButton = NSButton(title: "Trailing", target: nil, action: nil)
        private(set) var rescuedTargets: [NSView] = []

        override var keyViewLoopSections: [[NSView]] {
            [[firstField, middleButton, trailingButton]]
        }

        override var preferredInitialFocusView: NSView? {
            firstField
        }

        init() {
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
            for subview in [firstField, middleButton, trailingButton] {
                subview.frame = NSRect(x: 16, y: 16, width: 120, height: 24)
                root.addSubview(subview)
            }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = root
            super.init(window: window)
        }

        override func didRescueFocus(to view: NSView) {
            rescuedTargets.append(view)
        }
    }

    private final class TestAudioPlaybackBackend: DictationAudioPlaybackBackend {
        let url: URL
        var duration: TimeInterval = 8.0
        var currentTime: TimeInterval = 0
        private(set) var isPlaying = false
        var onDidFinish: (() -> Void)?

        init(url: URL) {
            self.url = url
        }

        func play() -> Bool {
            isPlaying = true
            return true
        }

        func pause() {
            isPlaying = false
        }

        func stop() {
            isPlaying = false
            currentTime = 0
        }
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeKeyEvent(
        keyCode: Int,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func flushMainQueue() {
        let expectation = expectation(description: "Flush main queue runloop turn")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)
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

    private func writeDictationSession(
        store: VoiceSessionStore,
        text: String,
        withAudio: Bool
    ) throws -> VoiceSessionID {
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
            targetLease: TargetLease(bundleIdentifier: "com.example.focus", processIdentifier: 1_234)
        )
        let dir = try store.createSession(snapshot: snapshot)
        if withAudio {
            let audioURL = dir.appendingPathComponent("capture.caf")
            try Data(repeating: 0x01, count: 1_024).write(to: audioURL)
        }
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: snapshot.speechProvider.id,
            modelVersion: "1"
        )
        try store.saveRawTranscript(raw, for: sessionID)
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            correctionCandidate: nil,
            validationOutcome: .notApplicable
        )
        try store.saveFinalTranscript(final, for: sessionID)
        return sessionID
    }

    // MARK: - AccessibleWindowController Base Class

    func testAccessibleWindowControllerAttachesAutomaticallyRescuesFocusAndDetachesOnClose() throws {
        let controller = SampleAccessibleWindowController()
        let window = try XCTUnwrap(controller.window)

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.firstField)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        let loop = walkClosedKeyViewLoop(startingAt: controller.firstField)
        XCTAssertEqual(loop.count, 3)
        XCTAssertTrue(loop[0] === controller.firstField)
        XCTAssertTrue(loop[1] === controller.middleButton)
        XCTAssertTrue(loop[2] === controller.trailingButton)

        // Focus rescue on disable.
        XCTAssertTrue(window.makeFirstResponder(controller.middleButton))
        controller.setControlEnabled(controller.middleButton, isEnabled: false)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.firstField
        )
        XCTAssertTrue(controller.rescuedTargets.last === controller.firstField)

        // Focus rescue on hide of preferred initial control.
        controller.setViewVisibility(controller.firstField, isHidden: true)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.trailingButton
        )
        XCTAssertTrue(controller.rescuedTargets.last === controller.trailingButton)

        // Zero-observer teardown on window close.
        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    func testAccessibleWindowControllerDetachesObserversOnDeinit() {
        weak var weakManager: WindowFocusManager?
        autoreleasepool {
            let controller = SampleAccessibleWindowController()
            weakManager = controller.focusManagerForTesting
            XCTAssertTrue(controller.focusManagerForTesting.isAttached)
            XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)
        }
        XCTAssertNil(weakManager)
    }

    // MARK: - DictationHistoryWindowController

    func testDictationHistoryWindowControllerClosedLoopFocusRescueAndTeardown() throws {
        let base = try makeTempDir(prefix: "history-focus")
        let store = VoiceSessionStore(baseDirectory: base)
        _ = try writeDictationSession(store: store, text: "Keyboard navigation check", withAudio: true)

        let player = DictationAudioPlayer { url in
            TestAudioPlaybackBackend(url: url)
        }
        let controller = DictationHistoryWindowController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base,
            audioPlayer: player
        )
        let window = try XCTUnwrap(controller.window)

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.searchField)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        let retranscribeButton = try XCTUnwrap(controller.retranscribeButton)
        let deleteAudioButton = try XCTUnwrap(controller.deleteAudioButton)
        let deleteSessionButton = try XCTUnwrap(controller.deleteSessionButton)
        let copyButton = try XCTUnwrap(controller.copyButton)
        let insertButton = try XCTUnwrap(controller.insertButton)

        let expectedLoop: [NSView] = [
            controller.searchField,
            controller.tableView,
            controller.playPauseButton,
            controller.scrubSlider,
            controller.enginePopup,
            controller.tonePopup,
            retranscribeButton,
            controller.transcriptTextView,
            deleteAudioButton,
            deleteSessionButton,
            copyButton,
            insertButton
        ]
        let actualLoop = walkClosedKeyViewLoop(startingAt: controller.searchField)
        XCTAssertEqual(actualLoop.count, expectedLoop.count)
        for (actual, expected) in zip(actualLoop, expectedLoop) {
            XCTAssertTrue(actual === expected)
        }

        // Dynamic enablement focus rescue.
        XCTAssertTrue(window.makeFirstResponder(copyButton))
        controller.setControlEnabled(copyButton, isEnabled: false)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.searchField
        )
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === copyButton }))

        // Dynamic visibility update when clearing selection hides detail controls.
        controller.selectSession(nil)
        flushMainQueue()
        let emptyLoop = walkClosedKeyViewLoop(startingAt: controller.searchField)
        XCTAssertEqual(emptyLoop.count, 2)
        XCTAssertTrue(emptyLoop[0] === controller.searchField)
        XCTAssertTrue(emptyLoop[1] === controller.tableView)

        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    // MARK: - CrashReporterWindowController

    func testCrashReporterWindowControllerClosedLoopFocusRescueAndTeardown() throws {
        let reportsDir = try makeTempDir(prefix: "crash-focus")
        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: nil,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: reportsDir,
            loadPreviewImmediately: false
        )
        let window = try XCTUnwrap(controller.window)

        let identityCheckbox = try XCTUnwrap(controller.includeIdentityCheckbox)
        let logsCheckbox = try XCTUnwrap(controller.includeLogsCheckbox)
        let ipsCheckbox = try XCTUnwrap(controller.includeIPSCheckbox)
        let previewTextView = try XCTUnwrap(controller.previewTextView)
        let dismissButton = try XCTUnwrap(controller.dismissButton)
        let reportButton = try XCTUnwrap(controller.reportIssueButton)
        let revealButton = try XCTUnwrap(controller.revealButton)
        let exportButton = try XCTUnwrap(controller.exportButton)

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === identityCheckbox)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        // Disabled ipsCheckbox and revealButton must be excluded from the closed loop.
        let expectedLoop: [NSView] = [
            identityCheckbox,
            logsCheckbox,
            previewTextView,
            dismissButton,
            reportButton,
            exportButton
        ]
        let actualLoop = walkClosedKeyViewLoop(startingAt: identityCheckbox)
        XCTAssertEqual(actualLoop.count, expectedLoop.count)
        for (actual, expected) in zip(actualLoop, expectedLoop) {
            XCTAssertTrue(actual === expected)
        }
        XCTAssertFalse(actualLoop.contains(where: { $0 === ipsCheckbox }))
        XCTAssertFalse(actualLoop.contains(where: { $0 === revealButton }))

        // Dynamic enablement focus rescue when exportButton disables while focused.
        XCTAssertTrue(window.makeFirstResponder(exportButton))
        controller.setControlEnabled(exportButton, isEnabled: false)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === identityCheckbox
        )
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === exportButton }))

        // Enabling revealButton via KVO brings it into the loop on the next turn.
        revealButton.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(controller.activeKeyViews.contains(where: { $0 === revealButton }))

        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    // MARK: - TranscriptionStudioWindowController & TranscriptionDropZoneView

    func testTranscriptionStudioWindowControllerClosedLoopFocusRescueAndTeardown() throws {
        let scratchRoot = try makeTempDir(prefix: "studio-focus")
        let queue = BatchTranscriptionQueue(
            registry: SpeechProviderRegistry(providers: []),
            scratchRootDirectory: scratchRoot
        )
        let controller = TranscriptionStudioWindowController(queue: queue)
        let window = try XCTUnwrap(controller.window)

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.addFilesButton)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        // With no items, transcriptTableView is hidden and footerCopy/footerExport are disabled.
        let expectedLoop: [NSView] = [
            controller.addFilesButton,
            controller.providerPopup,
            controller.dropZoneView,
            controller.queueTableView,
            controller.exportSegmentedControl,
            controller.footerTranscribeButton
        ]
        let actualLoop = walkClosedKeyViewLoop(startingAt: controller.addFilesButton)
        XCTAssertEqual(actualLoop.count, expectedLoop.count)
        for (actual, expected) in zip(actualLoop, expectedLoop) {
            XCTAssertTrue(actual === expected)
        }

        // Dynamic enablement focus rescue.
        XCTAssertTrue(window.makeFirstResponder(controller.footerTranscribeButton))
        controller.setControlEnabled(controller.footerTranscribeButton, isEnabled: false)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.addFilesButton
        )
        XCTAssertFalse(
            controller.activeKeyViews.contains(where: { $0 === controller.footerTranscribeButton })
        )

        // Dynamic visibility focus rescue on dropZoneView.
        XCTAssertTrue(window.makeFirstResponder(controller.dropZoneView))
        controller.setViewVisibility(controller.dropZoneView, isHidden: true)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.addFilesButton
        )

        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    func testTranscriptionDropZoneViewSupportsKeyboardFocusActivationVoiceOverAndFocusRing() throws {
        DevTypeFocusRing.fullKeyboardAccessOverride = true
        DevTypeFocusRing.keyWindowOverride = true

        let dropZone = TranscriptionDropZoneView(prompt: "Drop media files or press Space")
        dropZone.frame = NSRect(x: 0, y: 0, width: 240, height: 84)
        var activations = 0
        dropZone.onClicked = { activations += 1 }

        XCTAssertTrue(dropZone.acceptsFirstResponder)
        XCTAssertEqual(dropZone.accessibilityRole(), .button)
        XCTAssertTrue(PreferencesPaneViewController.isFocusableControl(dropZone))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(dropZone)

        // Focus ring tracks first-responder state.
        XCTAssertFalse(dropZone.isShowingFocusRing)
        XCTAssertTrue(window.makeFirstResponder(dropZone))
        XCTAssertTrue(dropZone.isShowingFocusRing)

        // Space and Return activate; modified Space does not.
        dropZone.keyDown(with: try makeKeyEvent(keyCode: kVK_Space, characters: " "))
        XCTAssertEqual(activations, 1)

        dropZone.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r"))
        XCTAssertEqual(activations, 2)

        dropZone.keyDown(with: try makeKeyEvent(keyCode: kVK_Space, characters: " ", modifiers: [.command]))
        XCTAssertEqual(activations, 2)

        // VoiceOver press activates.
        XCTAssertTrue(dropZone.accessibilityPerformPress())
        XCTAssertEqual(activations, 3)

        // Resigning first responder clears focus ring.
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(dropZone.isShowingFocusRing)

        // Registered as an interactive KVO observation target in WindowFocusManager.
        let manager = WindowFocusManager()
        manager.attach(to: window)
        XCTAssertTrue(manager.activeViews.contains(where: { $0 === dropZone }))
        let rebuildsBefore = manager.rebuildCountForTesting
        dropZone.isHidden = true
        flushMainQueue()
        XCTAssertEqual(manager.rebuildCountForTesting, rebuildsBefore + 1)
        XCTAssertFalse(manager.activeViews.contains(where: { $0 === dropZone }))

        window.close()
        XCTAssertEqual(manager.totalObserverCount, 0)
    }

    // MARK: - BulkTagEditController

    func testBulkTagEditControllerClosedLoopFocusRescueAndTeardown() {
        let snippets = [
            SnippetModel(title: "One", triggerKeyword: ";one", replacementText: "One", tags: ["work"])
        ]
        let controller = BulkTagEditController(snippets: snippets, loc: .shared) { _ in }
        let panel = BulkTagEditKeyablePanel(
            contentRect: NSRect(origin: .zero, size: BulkTagEditSheet.panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        controller.viewDidAppear()

        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === controller.addTagsField)
        XCTAssertGreaterThan(controller.focusManager.totalObserverCount, 0)

        // Initially applyButton is disabled, so loop visits addTagsField -> removeTagsField -> cancelButton.
        let initialLoop = walkClosedKeyViewLoop(startingAt: controller.addTagsField)
        XCTAssertEqual(initialLoop.count, 3)
        XCTAssertTrue(initialLoop[0] === controller.addTagsField)
        XCTAssertTrue(initialLoop[1] === controller.removeTagsField)
        XCTAssertTrue(initialLoop[2] === controller.cancelButton)

        // Entering a new tag enables applyButton and adds it to the closed loop.
        controller.addTagsField.stringValue = "urgent"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertTrue(controller.applyButton.isEnabled)

        let enabledLoop = walkClosedKeyViewLoop(startingAt: controller.addTagsField)
        XCTAssertEqual(enabledLoop.count, 4)
        XCTAssertTrue(enabledLoop[3] === controller.applyButton)

        // Clearing input while applyButton holds focus rescues focus back to addTagsField.
        XCTAssertTrue(panel.makeFirstResponder(controller.applyButton))
        controller.addTagsField.stringValue = ""
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: panel) === controller.addTagsField
        )

        panel.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    // MARK: - Source-Contract Focus Audit

    func testAllAppCoreWindowAndFormPanelControllersWireFocusManagement() throws {
        let appCoreDir = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore", isDirectory: true)
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: appCoreDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )

        var familyContents: [String: [String]] = [:]
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let relativePath = fileURL.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            let family = SourceTree.familyPrimary(of: relativePath)
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            familyContents[family, default: []].append(text)
        }

        let files = familyContents.keys.sorted().map { family in
            (path: family, contents: familyContents[family, default: []].joined(separator: "\n"))
        }

        // Verify explicitly delegated/legacy window controllers still retain their focus wiring.
        let prefsVC = try SourceTree.text("Sources/DevTypeAppCore/Preferences/PreferencesViewController.swift")
        XCTAssertTrue(
            prefsVC.contains("NSHostingController") && prefsVC.contains("PreferencesRootView"),
            "PreferencesWindowController delegates focus ownership to SwiftUI-hosted PreferencesViewController"
        )
        let recoveredDictationSource = try SourceTree.text(
            "Sources/DevTypeAppCore/RecoveredDictationWindowController.swift"
        )
        XCTAssertTrue(
            recoveredDictationSource.contains("NSHostingController")
                && recoveredDictationSource.contains("requestInitialFocus()"),
            "RecoveredDictationWindowController delegates focus ownership to SwiftUI-hosted RecoveredDictationView"
        )
        let shortcutsSource = try SourceTree.text("Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift")
        XCTAssertTrue(
            shortcutsSource.contains("KeyViewLoop.connect(") && shortcutsSource.contains("initialFirstResponder"),
            "ShortcutReferenceWindowController must retain its KeyViewLoop.connect and initialFirstResponder wiring"
        )

        let violations = Self.auditFocusWiring(
            in: files,
            verifiedDelegations: [
                "Sources/DevTypeAppCore/PreferencesWindowController.swift",
                "Sources/DevTypeAppCore/RecoveredDictationWindowController.swift",
                "Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift"
            ]
        )
        XCTAssertEqual(
            violations,
            [],
            "Every NSWindowController and FormKeyablePanel controller in Sources/DevTypeAppCore/ must wire focus management"
        )
    }

    func testFocusAuditCatchesUnwiredWindowAndPanelControllersAndAcceptsCompliantOnes() {
        let unwiredWindow = """
        import AppKit
        final class MockUnwiredWindowController: NSWindowController {
            func open() {}
        }
        """
        let unwiredPanel = """
        import AppKit
        final class MockUnwiredPanel: FormKeyablePanel {
            override var canBecomeMain: Bool { false }
        }
        final class MockUnwiredPanelController: NSViewController {}
        """
        let wiredWindow = """
        import AppKit
        final class MockAccessibleWindowController: AccessibleWindowController {
            override var keyViewLoopSections: [[NSView]] { [] }
        }
        """
        let wiredPanel = """
        import AppKit
        final class MockPanel: FormKeyablePanel {}
        final class MockPanelController: AccessiblePanelController {}
        """
        let commentOnlyTrap = """
        import AppKit
        // WindowFocusManager mentioned only in a comment must not satisfy the audit.
        final class MockCommentOnlyWindowController: NSWindowController {}
        """

        let violations = Self.auditFocusWiring(in: [
            (path: "MockUnwiredWindowController.swift", contents: unwiredWindow),
            (path: "MockUnwiredPanelSheet.swift", contents: unwiredPanel),
            (path: "MockAccessibleWindowController.swift", contents: wiredWindow),
            (path: "MockPanelSheet.swift", contents: wiredPanel),
            (path: "MockCommentOnlyWindowController.swift", contents: commentOnlyTrap)
        ])

        XCTAssertEqual(
            violations,
            [
                "MockUnwiredWindowController.swift",
                "MockUnwiredPanelSheet.swift",
                "MockCommentOnlyWindowController.swift"
            ]
        )
    }

    // MARK: - Audit Helpers

    private static let focusManagementTokens = [
        "AccessibleWindowController",
        "AccessiblePanelController",
        "WindowFocusManager",
        "KeyViewLoopCoordinator"
    ]

    private static func auditFocusWiring(
        in files: [(path: String, contents: String)],
        verifiedDelegations: Set<String> = []
    ) -> [String] {
        var violations: [String] = []
        for file in files {
            if verifiedDelegations.contains(file.path) {
                continue
            }
            let code = strippingComments(file.contents)
            let isBaseDefinition = code.contains("class AccessibleWindowController: NSWindowController")
                || code.contains("class FormKeyablePanel: NSPanel")
            if isBaseDefinition {
                continue
            }

            let declaresWindowController = matchesRegex(
                #"\bclass\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*[^\{\n]*\bNSWindowController\b"#,
                in: code
            )
            let usesFormKeyablePanel = matchesRegex(
                #"\bclass\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*[^\{\n]*\bFormKeyablePanel\b"#,
                in: code
            ) || code.contains("FormKeyablePanel(")

            guard declaresWindowController || usesFormKeyablePanel else {
                continue
            }

            let hasFocusWiring = focusManagementTokens.contains { code.contains($0) }
            if !hasFocusWiring {
                violations.append(file.path)
            }
        }
        return violations
    }

    private static func matchesRegex(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func strippingComments(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            if scalars[i] == "/", i + 1 < scalars.count {
                if scalars[i + 1] == "/" {
                    while i < scalars.count, scalars[i] != "\n" { i += 1 }
                    continue
                }
                if scalars[i + 1] == "*" {
                    var depth = 0
                    while i < scalars.count {
                        if scalars[i] == "/", i + 1 < scalars.count, scalars[i + 1] == "*" {
                            depth += 1
                            i += 2
                        } else if scalars[i] == "*", i + 1 < scalars.count, scalars[i + 1] == "/" {
                            depth -= 1
                            i += 2
                            if depth == 0 { break }
                        } else {
                            i += 1
                        }
                    }
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }
}
