import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillInPanelEnhancementTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        FillInDraftStore.shared.clearAll()
    }

    override func tearDown() {
        FillInDraftStore.shared.clearAll()
        super.tearDown()
    }

    // MARK: - FillInDraftStore

    func testDraftStoreSaveRestoreClearAndTTLExpiry() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = FillInDraftStore(ttl: 300, now: { now })
        let fields = [
            FillField(id: 1, name: "Recipient", kind: .text, defaultValue: ""),
            FillField(id: 2, name: "Body", kind: .area, defaultValue: "Hello")
        ]
        let key = FillInDraftStore.Key(title: "Follow-up", fields: fields)

        XCTAssertNil(store.restore(for: key))

        store.save([1: "Ada", 2: "Line 1\nLine 2"], for: key)
        XCTAssertEqual(store.restore(for: key), [1: "Ada", 2: "Line 1\nLine 2"])

        // Still valid just before the 5-minute TTL expires.
        now = now.addingTimeInterval(299)
        XCTAssertEqual(store.restore(for: key), [1: "Ada", 2: "Line 1\nLine 2"])

        // Expired at 5 minutes.
        now = now.addingTimeInterval(1)
        XCTAssertNil(store.restore(for: key))

        // Re-save and explicitly clear.
        store.save([1: "Grace"], for: key)
        XCTAssertEqual(store.restore(for: key), [1: "Grace"])
        store.clear(for: key)
        XCTAssertNil(store.restore(for: key))
    }

    func testDraftStoreKeyDistinguishesTitleAndFieldSignature() {
        let store = FillInDraftStore()
        let fieldsA = [FillField(id: 1, name: "Role", kind: .popup(options: ["Dev", "PM"]), defaultValue: "Dev")]
        let fieldsB = [FillField(id: 1, name: "Role", kind: .popup(options: ["Dev", "QA"]), defaultValue: "Dev")]

        let keyA = FillInDraftStore.Key(title: "Intro", fields: fieldsA)
        let keyDifferentTitle = FillInDraftStore.Key(title: "Outro", fields: fieldsA)
        let keyDifferentOptions = FillInDraftStore.Key(title: "Intro", fields: fieldsB)

        store.save([1: "PM"], for: keyA)
        XCTAssertEqual(store.restore(for: keyA), [1: "PM"])
        XCTAssertNil(store.restore(for: keyDifferentTitle))
        XCTAssertNil(store.restore(for: keyDifferentOptions))
    }

    func testDraftStoreRestoresDraftAcrossDynamicDefaultValueChangesWithinTTL() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = FillInDraftStore(ttl: 300, now: { now })
        let template = "Due: %filltext:name=Due:default={{date:iso:+7d}}% Client: %filltext:name=Client:default={{clipboard}}%"

        let first = MacroRenderer.expand(
            content: template,
            clipboardText: "Acme Corp",
            now: now,
            environment: MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0) ?? .current)
        )
        let firstKey = FillInDraftStore.Key(title: "Follow-up", fields: first.fillFields)
        store.save([0: "2023-11-25", 1: "Custom Client"], for: firstKey)

        // Advance clock within TTL and change clipboard so evaluated defaultValue changes while rawDefaultValue stays identical.
        now = now.addingTimeInterval(120)
        let second = MacroRenderer.expand(
            content: template,
            clipboardText: "Globex Inc",
            now: now.addingTimeInterval(86_400),
            environment: MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0) ?? .current)
        )
        XCTAssertNotEqual(first.fillFields.map(\.defaultValue), second.fillFields.map(\.defaultValue))
        XCTAssertEqual(first.fillFields.map(\.rawDefaultValue), second.fillFields.map(\.rawDefaultValue))

        let secondKey = FillInDraftStore.Key(title: "Follow-up", fields: second.fillFields)
        XCTAssertEqual(store.restore(for: secondKey), [0: "2023-11-25", 1: "Custom Client"])
    }

    // MARK: - Unpinned draft save, restore, banner, clear, and submit

    func testUnpinnedDirtyDismissSavesDraftReleasesSuspensionAndReopenRestoresAndClears() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = FillInDraftStore(ttl: 300, now: { now })
        let fields = [
            FillField(id: 1, name: "Name", kind: .text, defaultValue: "Default Name"),
            FillField(id: 2, name: "Notes", kind: .area, defaultValue: "Default Notes"),
            FillField(id: 3, name: "Priority", kind: .popup(options: ["Low", "High"]), defaultValue: "Low"),
            FillField(id: 4, name: "Include footer", kind: .part, defaultValue: "yes")
        ]

        var firstResult: [Int: String]? = [:]
        var firstCompletionCount = 0
        let firstPanel = FillInPanel.present(
            title: "Status Update",
            fields: fields,
            draftStore: store
        ) { values in
            firstResult = values
            firstCompletionCount += 1
        }
        XCTAssertTrue(EventTapEngine.shared.matchingSuspended)

        let firstViews = descendants(of: try XCTUnwrap(firstPanel.contentView))
        let nameField = try XCTUnwrap(firstViews.compactMap { $0 as? GlassTextField }.first)
        // The panel focuses its first field, so the window's shared field editor (an NSTextView
        // editing the Name field) is in the hierarchy too; the Notes area is the one that is not it.
        let notesView = try XCTUnwrap(firstViews.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        let popup = try XCTUnwrap(firstViews.compactMap { $0 as? NSPopUpButton }.first)
        let toggle = try XCTUnwrap(firstViews.compactMap { $0 as? NSSwitch }.first)

        nameField.stringValue = "Bharath"
        notesView.string = "Line A\nLine B"
        popup.selectItem(withTitle: "High")
        toggle.state = .off

        // Outside click while unpinned saves draft, closes panel, and releases matching suspension.
        FillInPanel.dismissFromOutsideInteraction()

        XCTAssertEqual(firstCompletionCount, 1)
        XCTAssertNil(firstResult)
        XCTAssertFalse(firstPanel.isVisible)
        XCTAssertFalse(EventTapEngine.shared.matchingSuspended)

        let key = FillInDraftStore.Key(title: "Status Update", fields: fields)
        XCTAssertEqual(
            store.restore(for: key),
            [1: "Bharath", 2: "Line A\nLine B", 3: "High", 4: "no"]
        )

        // Reopen within TTL: values are restored and the "Draft restored" banner + Clear button appear.
        now = now.addingTimeInterval(60)
        let secondPanel = FillInPanel.present(
            title: "Status Update",
            fields: fields,
            draftStore: store
        ) { _ in }
        defer { secondPanel.close() }

        secondPanel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(secondPanel.frame.width, 460, accuracy: 0.5)
        XCTAssertLessThanOrEqual(secondPanel.contentLayoutRect.height, 540)

        let secondViews = descendants(of: try XCTUnwrap(secondPanel.contentView))
        let restoredName = try XCTUnwrap(secondViews.compactMap { $0 as? GlassTextField }.first)
        let restoredNotes = try XCTUnwrap(secondViews.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        let restoredPopup = try XCTUnwrap(secondViews.compactMap { $0 as? NSPopUpButton }.first)
        let restoredToggle = try XCTUnwrap(secondViews.compactMap { $0 as? NSSwitch }.first)
        let clearButton = try XCTUnwrap(
            secondViews.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("clearDraftTapped")
            }
        )

        XCTAssertFalse(clearButton.isHidden)
        XCTAssertEqual(restoredName.stringValue, "Bharath")
        XCTAssertEqual(restoredNotes.string, "Line A\nLine B")
        XCTAssertEqual(restoredPopup.titleOfSelectedItem, "High")
        XCTAssertEqual(restoredToggle.state, .off)

        // Clicking Clear removes the draft from the store, resets controls to defaults, and hides the banner.
        clearButton.performClick(nil)

        XCTAssertNil(store.restore(for: key))
        XCTAssertEqual(restoredName.stringValue, "Default Name")
        XCTAssertEqual(restoredNotes.string, "Default Notes")
        XCTAssertEqual(restoredPopup.titleOfSelectedItem, "Low")
        XCTAssertEqual(restoredToggle.state, .on)
        XCTAssertTrue(clearButton.superview?.isHidden ?? false)
    }

    func testSubmittingFormClearsStoredDraft() throws {
        let store = FillInDraftStore()
        let fields = [FillField(id: 1, name: "Topic", kind: .text, defaultValue: "")]
        let key = FillInDraftStore.Key(title: "Meeting", fields: fields)
        store.save([1: "Roadmap"], for: key)

        var submitted: [Int: String]?
        let panel = FillInPanel.present(
            title: "Meeting",
            fields: fields,
            draftStore: store
        ) { values in
            submitted = values
        }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let insertButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("submitTapped")
            }
        )
        insertButton.performClick(nil)

        XCTAssertEqual(submitted, [1: "Roadmap"])
        XCTAssertNil(store.restore(for: key))
    }

    // MARK: - Pin toggle

    func testPinToggleBlocksOutsideDismissalUntilUnpinned() throws {
        let store = FillInDraftStore()
        let fields = [FillField(id: 1, name: "Item", kind: .text, defaultValue: "")]
        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Pinned Form",
            fields: fields,
            draftStore: store
        ) { _ in
            completionCount += 1
        }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let pinButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("togglePinTapped")
            }
        )

        // Pin the form.
        pinButton.performClick(nil)
        XCTAssertEqual(pinButton.state, .on)

        // Outside click must be ignored while pinned.
        FillInPanel.dismissFromOutsideInteraction()
        XCTAssertEqual(completionCount, 0)
        XCTAssertTrue(panel.isVisible)

        // Unpin the form and verify outside interaction now dismisses it cleanly.
        pinButton.performClick(nil)
        XCTAssertEqual(pinButton.state, .off)

        FillInPanel.dismissFromOutsideInteraction()
        XCTAssertEqual(completionCount, 1)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(EventTapEngine.shared.matchingSuspended)
    }

    // MARK: - Multiline key routing

    func testMultilineAreaReturnInsertsNewlineAndCommandReturnSubmits() throws {
        let store = FillInDraftStore()
        let fields = [
            FillField(id: 1, name: "Notes", kind: .area, defaultValue: "First line")
        ]
        var submitted: [Int: String]?
        let panel = FillInPanel.present(
            title: "Multiline",
            fields: fields,
            draftStore: store
        ) { values in
            submitted = values
        }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))

        // Plain Return inside .area inserts a newline instead of submitting.
        let returnEvent = try keyEvent(panel: panel, keyCode: 36, modifiers: [])
        XCTAssertTrue(panel.performKeyEquivalent(with: returnEvent))
        XCTAssertNil(submitted, "Plain Return in .area must not submit the form")
        XCTAssertEqual(editor.string, "First line\n")

        // Command-Return submits from inside .area.
        let cmdReturnEvent = try keyEvent(panel: panel, keyCode: 36, modifiers: [.command])
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturnEvent))
        XCTAssertEqual(submitted, [1: "First line\n"])
    }

    // MARK: - Non-text initial focus & nextKeyView traversal

    func testPopupFirstFieldReceivesInitialFocusAndWiresNextKeyView() throws {
        let store = FillInDraftStore()
        let fields = [
            FillField(id: 1, name: "Environment", kind: .popup(options: ["Staging", "Prod"]), defaultValue: "Staging"),
            FillField(id: 2, name: "Notify team", kind: .part, defaultValue: "yes")
        ]
        let panel = FillInPanel.present(
            title: "Deploy",
            fields: fields,
            draftStore: store
        ) { _ in }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let popup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSSwitch }.first)

        XCTAssertTrue(
            panel.firstResponder === popup,
            "Opening a form whose first field is .popup must assign firstResponder to the popup"
        )
        XCTAssertTrue(popup.nextKeyView === toggle)
        XCTAssertNotNil(toggle.nextKeyView)
    }

    func testPartFirstFieldReceivesInitialFocus() throws {
        let store = FillInDraftStore()
        let fields = [
            FillField(id: 1, name: "Include signature", kind: .part, defaultValue: "yes")
        ]
        let panel = FillInPanel.present(
            title: "Signature",
            fields: fields,
            draftStore: store
        ) { _ in }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSSwitch }.first)

        XCTAssertTrue(
            panel.firstResponder === toggle,
            "Opening a form whose first field is .part must assign firstResponder to the switch"
        )
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func keyEvent(
        panel: NSPanel,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }
}
