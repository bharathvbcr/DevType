import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillInRememberHistoryTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        FillInDraftStore.shared.clearAll()
        FillInHistoryStore.shared.clearAll()
    }

    override func tearDown() {
        FillInDraftStore.shared.clearAll()
        FillInHistoryStore.shared.clearAll()
        super.tearDown()
    }

    // MARK: - FillInHistoryStore

    func testHistoryStoreSavesAndRestoresOnlyRememberedFields() {
        let store = FillInHistoryStore()
        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "Acme", rememberLastValue: true),
            FillField(id: 1, name: "Ticket", kind: .text, defaultValue: "", rememberLastValue: false),
            FillField(id: 2, name: "Product", kind: .popup(options: ["Core", "Pro"]), defaultValue: "Core", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "Support Reply", fields: fields)

        store.save([0: "Globex", 1: "TKT-123", 2: "Pro"], for: key, fields: fields)

        XCTAssertEqual(
            store.restore(for: key, fields: fields),
            [0: "Globex", 2: "Pro"]
        )

        store.clear(for: key)
        XCTAssertNil(store.restore(for: key, fields: fields))
    }

    func testHistoryStoreLocalFilePersistenceExcludesCloudBackup() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-fillin-history-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("history.json")

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "Batch Ticket", fields: fields)

        let writer = FillInHistoryStore(storageURL: fileURL)
        writer.save([0: "Initech"], for: key, fields: fields)

        let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let reader = FillInHistoryStore(storageURL: fileURL)
        XCTAssertEqual(reader.restore(for: key, fields: fields), [0: "Initech"])
    }

    // MARK: - FillInPanel integration

    func testSubmitSavesRememberedFieldsAndReopenPrefillsWithResetAndClear() throws {
        let draftStore = FillInDraftStore()
        let historyStore = FillInHistoryStore()
        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "Acme", rememberLastValue: true),
            FillField(id: 1, name: "Ticket", kind: .text, defaultValue: "", rememberLastValue: false)
        ]
        let draftKey = FillInDraftStore.Key(title: "Support Reply", fields: fields)
        draftStore.save([0: "DraftCustomer", 1: "DRAFT-1"], for: draftKey)

        // First open: abandoned draft takes precedence over history.
        var submittedValues: [Int: String]?
        let firstPanel = FillInPanel.present(
            title: "Support Reply",
            fields: fields,
            draftStore: draftStore,
            historyStore: historyStore
        ) { values in
            submittedValues = values
        }

        let firstViews = descendants(of: try XCTUnwrap(firstPanel.contentView))
        let firstTextFields = firstViews.compactMap { $0 as? GlassTextField }
        let firstCustomer = try XCTUnwrap(firstTextFields.first { $0.tag == 0 })
        let firstTicket = try XCTUnwrap(firstTextFields.first { $0.tag == 1 })
        XCTAssertEqual(firstCustomer.stringValue, "DraftCustomer")
        XCTAssertEqual(firstTicket.stringValue, "DRAFT-1")

        firstCustomer.stringValue = "Globex"
        firstTicket.stringValue = "TKT-900"
        let insertButton = try XCTUnwrap(
            firstViews.compactMap { $0 as? CapsuleButton }.first { $0.keyEquivalent == "\r" }
        )
        insertButton.performClick(nil)

        XCTAssertEqual(submittedValues, [0: "Globex", 1: "TKT-900"])
        XCTAssertNil(draftStore.restore(for: draftKey))

        let historyKey = FillInHistoryStore.Key(title: "Support Reply", fields: fields)
        XCTAssertEqual(historyStore.restore(for: historyKey, fields: fields), [0: "Globex"])

        // Second open: Customer pre-fills from history; Ticket stays at its default.
        let secondPanel = FillInPanel.present(
            title: "Support Reply",
            fields: fields,
            draftStore: draftStore,
            historyStore: historyStore
        ) { _ in }
        defer { secondPanel.close() }

        let secondViews = descendants(of: try XCTUnwrap(secondPanel.contentView))
        let secondTextFields = secondViews.compactMap { $0 as? GlassTextField }
        let secondCustomer = try XCTUnwrap(secondTextFields.first { $0.tag == 0 })
        let secondTicket = try XCTUnwrap(secondTextFields.first { $0.tag == 1 })
        XCTAssertEqual(secondCustomer.stringValue, "Globex")
        XCTAssertEqual(secondTicket.stringValue, "")

        // Per-field reset restores the template default.
        let resetButton = try XCTUnwrap(
            secondViews.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "fillin.resetFieldButton.0"
            }
        )
        XCTAssertFalse(resetButton.isHidden)
        XCTAssertFalse(resetButton.accessibilityLabel()?.isEmpty ?? true)
        resetButton.performClick(nil)
        XCTAssertEqual(secondCustomer.stringValue, "Acme")
        XCTAssertTrue(resetButton.isHidden)

        // Form-level clear removes the snippet entry from FillInHistoryStore.
        let clearRememberedButton = try XCTUnwrap(
            secondViews.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "fillin.clearRememberedButton"
            }
        )
        XCTAssertFalse(clearRememberedButton.accessibilityLabel()?.isEmpty ?? true)
        clearRememberedButton.performClick(nil)
        XCTAssertNil(historyStore.restore(for: historyKey, fields: fields))
    }

    func testRememberedDynamicDefaultPrefillsAndResetRestoresFreshDynamicDefault() throws {
        let historyStore = FillInHistoryStore()
        let firstRunFields = [
            FillField(
                id: 0,
                name: "Client",
                kind: .text,
                defaultValue: "OldClip",
                rawDefaultValue: "{{clipboard}}",
                rememberLastValue: true
            )
        ]
        let key = FillInHistoryStore.Key(title: "Follow-Up", fields: firstRunFields)
        historyStore.save([0: "RememberedClient"], for: key, fields: firstRunFields)

        let secondRunFields = [
            FillField(
                id: 0,
                name: "Client",
                kind: .text,
                defaultValue: "FreshClip",
                rawDefaultValue: "{{clipboard}}",
                rememberLastValue: true
            )
        ]

        let panel = FillInPanel.present(
            title: "Follow-Up",
            fields: secondRunFields,
            draftStore: FillInDraftStore(),
            historyStore: historyStore
        ) { _ in }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let clientField = try XCTUnwrap(views.compactMap { $0 as? GlassTextField }.first { $0.tag == 0 })
        XCTAssertEqual(clientField.stringValue, "RememberedClient")

        let resetButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "fillin.resetFieldButton.0"
            }
        )
        XCTAssertFalse(resetButton.isHidden)
        resetButton.performClick(nil)
        XCTAssertEqual(clientField.stringValue, "FreshClip")
        XCTAssertTrue(resetButton.isHidden)
    }

    func testAllowsValueRetentionFalseNeverReadsOrWritesHistoryStore() throws {
        let historyStore = FillInHistoryStore()
        let fields = [
            FillField(id: 0, name: "Token", kind: .text, defaultValue: "DefaultSecret", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "API Key", fields: fields)
        historyStore.save([0: "PreExisting"], for: key, fields: fields)

        let panel = FillInPanel.present(
            title: "API Key",
            fields: fields,
            draftStore: FillInDraftStore(),
            historyStore: historyStore,
            allowsValueRetention: false
        ) { _ in }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let tokenField = try XCTUnwrap(views.compactMap { $0 as? GlassTextField }.first { $0.tag == 0 })
        // Must ignore pre-existing history and show the template default.
        XCTAssertEqual(tokenField.stringValue, "DefaultSecret")

        tokenField.stringValue = "SensitiveNewValue"
        let insertButton = try XCTUnwrap(
            views.compactMap { $0 as? CapsuleButton }.first { $0.keyEquivalent == "\r" }
        )
        insertButton.performClick(nil)

        // Must not overwrite historyStore.
        XCTAssertEqual(historyStore.restore(for: key, fields: fields), [0: "PreExisting"])
    }

    // MARK: - Authoring surfaces

    func testBuilderAndPillInspectorRoundTripRememberToggle() throws {
        let builder = FillInBuilderController(
            initial: FillInSpec(kind: .text, name: "Customer", defaultValue: "Acme", rememberLastValue: true),
            isEditing: true,
            onSave: { _ in },
            onCancel: {}
        )
        _ = builder.view

        XCTAssertEqual(builder.rememberLastValueSwitch.state, .on)
        XCTAssertFalse(builder.rememberLastValueSwitch.accessibilityLabel()?.isEmpty ?? true)
        XCTAssertTrue(builder.tokenPreviewLabel.stringValue.contains(":remember=yes"))
        XCTAssertTrue(builder.updateKeyViewLoop().contains { $0 === builder.rememberLastValueSwitch })

        var appliedAttachment: FillInTokenAttachment?
        let inspector = FillInPillInspectorController(
            token: .fillText(name: "Customer", defaultValue: "Acme", rememberLastValue: false),
            onApply: { appliedAttachment = $0 },
            onCancel: {}
        )
        _ = inspector.view
        XCTAssertEqual(inspector.rememberLastValueSwitch.state, .off)
        XCTAssertFalse(inspector.rememberLastValueSwitch.accessibilityLabel()?.isEmpty ?? true)

        inspector.rememberLastValueSwitch.state = .on
        XCTAssertTrue(inspector.applyChanges())
        let attachment = try XCTUnwrap(appliedAttachment)
        XCTAssertTrue(attachment.token.rememberLastValue)
        XCTAssertEqual(attachment.rawMacro, "%filltext:name=Customer:remember=yes:default=Acme%")
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
