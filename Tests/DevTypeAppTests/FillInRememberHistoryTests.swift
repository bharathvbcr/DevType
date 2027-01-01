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

    func testHistoryStoreReplacesAReadableFileWithAnOwnerOnlyOne() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-fillin-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("history.json")
        try Data("[]".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        // Held open across the save: the values must never be written into the readable file.
        let readableFile = try FileHandle(forReadingFrom: fileURL)
        defer { try? readableFile.close() }

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "Private", fields: fields)
        FillInHistoryStore(storageURL: fileURL).save([0: "Initech"], for: key, fields: fields)

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try readableFile.readToEnd(), Data("[]".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: tempDir.path),
            ["history.json"],
            "no staging file may be left behind"
        )
        XCTAssertEqual(
            FillInHistoryStore(storageURL: fileURL).restore(for: key, fields: fields),
            [0: "Initech"]
        )
    }

    func testHistoryStoreKeepsSessionValuesWhenTheFileCannotBeWritten() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-fillin-history-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // A non-empty directory at the destination makes the final rename fail.
        let fileURL = tempDir.appendingPathComponent("history.json", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fileURL.appendingPathComponent("occupied", isDirectory: true),
            withIntermediateDirectories: true
        )

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "Private", fields: fields)
        let store = FillInHistoryStore(storageURL: fileURL)
        store.save([0: "Initech"], for: key, fields: fields)

        XCTAssertEqual(store.restore(for: key, fields: fields), [0: "Initech"])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: tempDir.path),
            ["history.json"],
            "a failed write must not leave the values in a staging file"
        )
    }

    func testSharedHistoryStoreResolvesIsolatedSupportDirectoryPath() throws {
        let storageURL = try XCTUnwrap(FillInHistoryStore.shared.storageURL)
        let expectedURL = FillInHistoryStore.defaultStorageURL
        XCTAssertEqual(storageURL.standardizedFileURL, expectedURL.standardizedFileURL)
        XCTAssertEqual(storageURL.lastPathComponent, FillInHistoryStore.defaultFileName)
        XCTAssertEqual(
            storageURL.deletingLastPathComponent().standardizedFileURL,
            SupportDirectory.devType.standardizedFileURL
        )

        let realSupportDirectory = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("DevType", isDirectory: true).standardizedFileURL
        XCTAssertNotEqual(
            storageURL.deletingLastPathComponent().standardizedFileURL,
            realSupportDirectory
        )
        XCTAssertTrue(
            storageURL.standardizedFileURL.path.hasPrefix(
                FileManager.default.temporaryDirectory.standardizedFileURL.path
            )
        )
    }

    func testSharedHistoryStorePersistsWithRestrictedPermissionsAndRestoresAcrossInstances() throws {
        let storageURL = try XCTUnwrap(FillInHistoryStore.shared.storageURL)
        guard storageURL.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path
        ) else {
            return XCTFail("Refusing to write shared fill-in history outside the test scratch directory.")
        }

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true),
            FillField(id: 1, name: "Ticket", kind: .text, defaultValue: "", rememberLastValue: false)
        ]
        let key = FillInHistoryStore.Key(title: "Persisted Reply", fields: fields)

        FillInHistoryStore.shared.save([0: "Acme Corp", 1: "TKT-42"], for: key, fields: fields)

        XCTAssertTrue(FileManager.default.fileExists(atPath: storageURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: storageURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let resourceValues = try storageURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let reloaded = FillInHistoryStore(storageURL: FillInHistoryStore.defaultStorageURL)
        XCTAssertEqual(reloaded.restore(for: key, fields: fields), [0: "Acme Corp"])
    }

    func testClearAndClearAllRemovePersistedDataFromDisk() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-fillin-clear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("history.json")

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true)
        ]
        let firstKey = FillInHistoryStore.Key(title: "First Snippet", fields: fields)
        let secondKey = FillInHistoryStore.Key(title: "Second Snippet", fields: fields)

        let store = FillInHistoryStore(storageURL: fileURL)
        store.save([0: "Acme"], for: firstKey, fields: fields)
        store.save([0: "Globex"], for: secondKey, fields: fields)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        store.clear(for: firstKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let afterFirstClear = FillInHistoryStore(storageURL: fileURL)
        XCTAssertNil(afterFirstClear.restore(for: firstKey, fields: fields))
        XCTAssertEqual(afterFirstClear.restore(for: secondKey, fields: fields), [0: "Globex"])

        store.clear(for: secondKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        store.save([0: "Initech"], for: firstKey, fields: fields)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        store.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let afterClearAll = FillInHistoryStore(storageURL: fileURL)
        XCTAssertNil(afterClearAll.restore(for: firstKey, fields: fields))
    }

    func testClearAllRemovesCorruptPersistedFileEvenWhenEntriesEmpty() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-fillin-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent("history.json")
        try Data("{not valid json".utf8).write(to: fileURL)

        let fields = [
            FillField(id: 0, name: "Customer", kind: .text, defaultValue: "", rememberLastValue: true)
        ]
        let key = FillInHistoryStore.Key(title: "Corrupt Store", fields: fields)

        let store = FillInHistoryStore(storageURL: fileURL)
        XCTAssertNil(store.restore(for: key, fields: fields))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        store.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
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
