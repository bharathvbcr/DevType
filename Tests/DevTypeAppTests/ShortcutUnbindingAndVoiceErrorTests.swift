import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ShortcutUnbindingAndVoiceErrorTests: XCTestCase {
    private var savedDefaults: [String: Any?] = [:]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        for kind in BuiltInHotkey.allCases {
            savedDefaults[kind.defaultsKey] = defaults.object(forKey: kind.defaultsKey)
            defaults.removeObject(forKey: kind.defaultsKey)
        }
        savedDefaults[HotkeyPreferences.shortcutsDisabledKey] = defaults.object(
            forKey: HotkeyPreferences.shortcutsDisabledKey
        )
        defaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
    }

    override func tearDown() {
        HotkeyBindingApply.commitApplyHook = nil
        #if DEBUG
        DevTypeAlert.presenterOverride = nil
        #endif
        let defaults = UserDefaults.standard
        for (key, value) in savedDefaults {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        savedDefaults.removeAll()
        super.tearDown()
    }

    func testUnboundPersistenceRoundTripFallbackAndCorruptDefaults() throws {
        let defaults = UserDefaults.standard

        for kind in BuiltInHotkey.allCases {
            // Absent key resolves to fallback.
            defaults.removeObject(forKey: kind.defaultsKey)
            XCTAssertEqual(HotkeyPreferences.shortcut(for: kind), kind.fallback)

            // Explicit unbound state resolves to nil and is persisted in UserDefaults.
            HotkeyPreferences.setShortcut(nil, for: kind)
            XCTAssertNotNil(defaults.data(forKey: kind.defaultsKey))
            XCTAssertNil(HotkeyPreferences.shortcut(for: kind))

            // Reset removes the unbound sentinel and restores fallback.
            HotkeyPreferences.reset(kind)
            XCTAssertEqual(HotkeyPreferences.shortcut(for: kind), kind.fallback)
        }

        // Legacy DevTypeShortcut JSON remains readable.
        let legacy = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        let legacyData = try JSONEncoder().encode(legacy)
        defaults.set(legacyData, forKey: BuiltInHotkey.speakSelection.defaultsKey)
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, legacy)

        // Corrupt UserDefaults data falls back to default rather than silently unbinding.
        defaults.set(Data("corrupt-json".utf8), forKey: BuiltInHotkey.inlineSearch.defaultsKey)
        XCTAssertEqual(HotkeyPreferences.inlineSearchShortcut, .inlineSearchDefault)
    }

    func testCommitNilWithoutManagerPersistsUnboundAndPostsNotification() {
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        var reloads = 0
        HotkeyBindingApply.commit(nil, kind: .speakSelection, manager: nil) {
            reloads += 1
        }

        XCTAssertNil(HotkeyPreferences.speakSelectionShortcut)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(reloads, 1)
    }

    func testHotkeyManagerApplyNilUnbindsAndSkipsCarbonRegistration() {
        let manager = HotkeyManager()
        let status = manager.apply(nil, to: .speakSelection)

        XCTAssertEqual(status, noErr)
        XCTAssertNil(manager.speakSelectionShortcut)
        XCTAssertNil(HotkeyPreferences.speakSelectionShortcut)
        XCTAssertFalse(manager.isBuiltInRegistered(.speakSelection))
    }

    func testHomeAndShortcutReferenceRenderLocalizedNoneForUnboundShortcuts() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let noneText = loc.s("shortcut.none")

        HotkeyPreferences.inlineSearchShortcut = nil
        HotkeyPreferences.aiPaletteShortcut = nil
        HotkeyPreferences.voiceShortcut = nil
        HotkeyPreferences.speakSelectionShortcut = nil

        let entries = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: HotkeyPreferences.inlineSearchShortcut,
            aiPalette: HotkeyPreferences.aiPaletteShortcut,
            voice: HotkeyPreferences.voiceShortcut,
            speakSelection: HotkeyPreferences.speakSelectionShortcut
        )
        XCTAssertEqual(
            Array(entries.prefix(4).map(\.keyCaps)),
            [[noneText], [noneText], [noneText], [noneText]]
        )

        let home = HomeViewController(engine: EventTapEngine())
        let labels = descendants(of: home.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(noneText))
        XCTAssertFalse(labels.contains(DevTypeShortcut.inlineSearchDefault.keyCaps.joined(separator: " ")))
        XCTAssertFalse(labels.contains(DevTypeShortcut.aiPaletteDefault.keyCaps.joined(separator: " ")))
        XCTAssertFalse(labels.contains(DevTypeShortcut.voiceDefault.keyCaps.joined(separator: " ")))
    }

    func testVoicePreferencesRebindAndResetAlertOnCarbonFailure() throws {
        #if DEBUG
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let manager = HotkeyManager()
        let controller = VoicePreferencesViewController()
        controller.hotkeyManager = manager
        _ = controller.view

        var presentedAlerts: [(title: String, message: String, style: NSAlert.Style)] = []
        DevTypeAlert.presenterOverride = { title, message, style, _, _, handler in
            presentedAlerts.append((title, message, style))
            handler?(0)
        }
        HotkeyBindingApply.commitApplyHook = { _, _ in
            OSStatus(-9_878)
        }

        let collidingChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_D),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        let recorder = try XCTUnwrap(controller.voiceShortcutRecorder)
        recorder.onChange?(collidingChord)

        XCTAssertEqual(presentedAlerts.count, 1)
        XCTAssertEqual(presentedAlerts.first?.title, loc.s("prefs.hotkeys.failed.title"))
        XCTAssertEqual(presentedAlerts.first?.style, .warning)
        XCTAssertTrue(presentedAlerts.first?.message.contains(collidingChord.displayString) == true)

        controller.resetVoiceShortcut()

        XCTAssertEqual(presentedAlerts.count, 2)
        XCTAssertEqual(presentedAlerts.last?.title, loc.s("prefs.hotkeys.failed.title"))
        XCTAssertEqual(presentedAlerts.last?.style, .warning)
        XCTAssertTrue(
            presentedAlerts.last?.message.contains(DevTypeShortcut.voiceDefault.displayString) == true
        )
        #endif
    }

    func testShortcutRecorderPreservesDistinctAccessibilityLabelAcrossStates() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let expectedLabel = loc.s("prefs.hotkeys.speakSelection")
        let recorder = ShortcutRecorderView(
            shortcut: .speakSelectionDefault,
            accessibilityLabel: expectedLabel
        )
        var changes: [DevTypeShortcut?] = []
        recorder.onChange = { changes.append($0) }

        // Initial bound state.
        XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)
        XCTAssertEqual(
            recorder.accessibilityValue() as? String,
            DevTypeShortcut.speakSelectionDefault.displayString
        )

        // Armed state.
        XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)
        XCTAssertEqual(recorder.accessibilityValue() as? String, loc.s("shortcut.recording"))

        // Cleared state via Delete.
        let deleteEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{7f}",
                charactersIgnoringModifiers: "\u{7f}",
                isARepeat: false,
                keyCode: UInt16(kVK_Delete)
            )
        )
        recorder.keyDown(with: deleteEvent)
        XCTAssertNil(recorder.shortcut)
        XCTAssertEqual(changes.count, 1)
        XCTAssertNil(changes[0])
        XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)
        XCTAssertEqual(recorder.accessibilityValue() as? String, loc.s("shortcut.none"))

        // Re-bound state.
        XCTAssertTrue(recorder.accessibilityPerformPress())
        let boundEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .option],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "k",
                charactersIgnoringModifiers: "k",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_K)
            )
        )
        recorder.keyDown(with: boundEvent)
        let expectedShortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        XCTAssertEqual(recorder.shortcut, expectedShortcut)
        XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)
        XCTAssertEqual(recorder.accessibilityValue() as? String, expectedShortcut.displayString)
    }

    func testFailedDeliveryReceiptMapsToDeliveryRefusedMessageWhileTargetMismatchKeepsTargetChanged() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: nil,
            processIdentifier: 0,
            generation: SessionGeneration(rawValue: 1)
        )

        var failedState = VoiceSessionState(snapshot: snapshot, phase: .readyForDelivery)
        let failedReceipt = DeliveryReceipt(
            sessionID: snapshot.sessionID,
            generation: snapshot.generation,
            targetLease: snapshot.targetLease,
            deliveredTextLength: 0,
            evidenceQuality: .failed
        )
        _ = try VoiceSessionReducer.reduce(
            state: &failedState,
            event: .deliveryCompleted(failedReceipt),
            eventGeneration: snapshot.generation
        ).get()

        guard case .completed(.savedButNotInserted(_, let failedCause)) = failedState.phase else {
            return XCTFail("Expected .savedButNotInserted for .failed delivery receipt")
        }
        XCTAssertEqual(failedCause, .deliveryRefused)
        let failedMessage = VoiceDictationController.savedButNotInsertedMessage(
            for: failedCause,
            localization: loc
        )
        XCTAssertEqual(failedMessage, loc.s("voice.error.deliveryRefused"))
        XCTAssertNotEqual(failedMessage, loc.s("voice.error.targetChanged"))

        var mismatchState = VoiceSessionState(snapshot: snapshot, phase: .readyForDelivery)
        let mismatchReceipt = DeliveryReceipt(
            sessionID: snapshot.sessionID,
            generation: snapshot.generation,
            targetLease: snapshot.targetLease,
            deliveredTextLength: 0,
            evidenceQuality: .targetMismatch
        )
        _ = try VoiceSessionReducer.reduce(
            state: &mismatchState,
            event: .deliveryCompleted(mismatchReceipt),
            eventGeneration: snapshot.generation
        ).get()

        guard case .completed(.savedButNotInserted(_, let mismatchCause)) = mismatchState.phase else {
            return XCTFail("Expected .savedButNotInserted for .targetMismatch delivery receipt")
        }
        XCTAssertEqual(mismatchCause, .targetChanged)
        XCTAssertEqual(
            VoiceDictationController.savedButNotInsertedMessage(for: mismatchCause, localization: loc),
            loc.s("voice.error.targetChanged")
        )

        var invalidatedState = VoiceSessionState(snapshot: snapshot, phase: .readyForDelivery)
        _ = try VoiceSessionReducer.reduce(
            state: &invalidatedState,
            event: .targetLeaseInvalidated(reason: "Target application PID changed before delivery"),
            eventGeneration: snapshot.generation
        ).get()

        guard case .completed(.savedButNotInserted(_, let invalidatedCause)) = invalidatedState.phase else {
            return XCTFail("Expected .savedButNotInserted for .targetLeaseInvalidated")
        }
        XCTAssertEqual(invalidatedCause, .targetChanged)
        XCTAssertEqual(
            VoiceDictationController.savedButNotInsertedMessage(for: invalidatedCause, localization: loc),
            loc.s("voice.error.targetChanged")
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
