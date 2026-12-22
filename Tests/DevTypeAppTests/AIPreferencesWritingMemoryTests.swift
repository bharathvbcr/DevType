import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

/// Verifies the Preferences -> AI -> Writing Memory controls: global pause/resume toggle,
/// collapsible item inspector, single-entry deletion, and one-click reset.
@MainActor
final class AIPreferencesWritingMemoryTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-ai-prefs-style-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        DevTypeAlert.presenterOverride = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeIsolatedStore() -> WritingStyleMemoryStore {
        WritingStyleMemoryStore(
            fileURL: tempDir.appendingPathComponent(WritingStyleMemoryStore.archiveFileName),
            keyStore: InMemoryWritingStyleKeyStore(),
            appRuleStore: AppRuleStore(fileURL: tempDir.appendingPathComponent("app-rules.json")),
            voiceDictionaryProvider: { [:] },
            isSecureEventInputEnabled: { false },
            isSecureFieldFocused: { false }
        )
    }

    func testPauseResumeToggleUpdatesStoreAndSummary() {
        let store = makeIsolatedStore()
        let pane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            styleMemoryStore: store
        )
        _ = pane.view
        pane.reload()

        XCTAssertEqual(pane.writingMemorySwitch.state, .on)
        XCTAssertFalse(store.isPaused)

        // Pause learning via switch
        pane.writingMemorySwitch.state = .off
        if let action = pane.writingMemorySwitch.action {
            NSApp.sendAction(action, to: pane.writingMemorySwitch.target, from: pane.writingMemorySwitch)
        }
        XCTAssertTrue(store.isPaused)
        XCTAssertFalse(store.recordRepeatedPhrase("This should be ignored while paused"))

        // Resume learning via switch
        pane.writingMemorySwitch.state = .on
        if let action = pane.writingMemorySwitch.action {
            NSApp.sendAction(action, to: pane.writingMemorySwitch.target, from: pane.writingMemorySwitch)
        }
        XCTAssertFalse(store.isPaused)
        XCTAssertTrue(store.recordRepeatedPhrase("This should be captured once resumed"))
    }

    func testInspectorListsEntriesSupportsSingleDeletionAndResetRotatesSalt() throws {
        let store = makeIsolatedStore()
        XCTAssertTrue(store.recordVocabularyTerm("Kubernetes", spoken: "kube", source: .voiceDictionary))
        XCTAssertTrue(store.recordRepeatedPhrase("Thanks for reviewing this pull request"))
        XCTAssertTrue(store.setAppToneOverride("concise", for: "com.apple.dt.Xcode"))

        let pane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            styleMemoryStore: store
        )
        _ = pane.view
        pane.reload()

        XCTAssertEqual(pane.writingMemoryDisplayedEntries.count, 3)

        // Toggle inspector disclosure open
        let disclosure = try XCTUnwrap(pane.writingMemoryDisclosureButton)
        XCTAssertFalse(pane.isWritingMemoryExpanded)
        disclosure.performClick(nil)
        XCTAssertTrue(pane.isWritingMemoryExpanded)

        // Delete a single entry
        let firstID = try XCTUnwrap(pane.writingMemoryDisplayedEntries.first?.id)
        XCTAssertTrue(pane.deleteWritingMemoryEntry(id: firstID))
        XCTAssertEqual(pane.writingMemoryDisplayedEntries.count, 2)
        XCTAssertFalse(pane.writingMemoryDisplayedEntries.contains { $0.id == firstID })

        // Reset wipes archive and rotates salt
        let saltBeforeReset = store.saltFingerprint
        var announcements: [String] = []
        pane.statusAnnouncer = PreferencesStatusAnnouncer { message, _ in
            announcements.append(message)
        }

        pane.performWritingMemoryReset()

        XCTAssertTrue(pane.writingMemoryDisplayedEntries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.archiveURL.path))
        XCTAssertNotEqual(store.saltFingerprint, saltBeforeReset)
        XCTAssertEqual(announcements.last, LocalizationManager.shared.s("prefs.ai.writingMemory.reset.done"))
    }
}
