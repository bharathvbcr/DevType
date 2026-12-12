import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

/// An undecodable `devtype.hotkeyMacros` value used to load as `[]`, and the next
/// `HotkeyPreferences.saveMacros` replaced it. The raw bytes must survive in a quarantine key.
final class HotkeyMacroPersistenceTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "DevTypeHotkeyMacros-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        PersistedFileLoader.observer = nil
    }

    override func tearDown() {
        PersistedFileLoader.observer = nil
        defaults.removePersistentDomain(forName: suite)
    }

    private let corrupt = Data("[{\"keyCode\": \"not a number\"".utf8)

    private func preservedCopies() -> [Data] {
        defaults.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("devtype.hotkeyMacros.") }
            .compactMap { $0.value as? Data }
    }

    func testCorruptMacrosArePreservedAfterNextSaveAndLogged() {
        let lock = NSLock()
        var lines: [String] = []
        PersistedFileLoader.observer = { lock.lock(); lines.append($0); lock.unlock() }
        defaults.set(corrupt, forKey: HotkeyPreferences.macrosKey)

        XCTAssertTrue(HotkeyManager.loadMacros(defaults: defaults).isEmpty)
        HotkeyPreferences.saveMacros(
            [HotkeyMacroAction(id: 0, keyCode: 1, modifiers: 256, kind: .insertText, argument: "hi")],
            defaults: defaults
        )

        XCTAssertTrue(preservedCopies().contains(corrupt), "corrupt macros were overwritten")
        XCTAssertEqual(HotkeyManager.loadMacros(defaults: defaults).count, 1)
        lock.lock(); defer { lock.unlock() }
        let joined = lines.joined(separator: "\n")
        XCTAssertTrue(joined.contains("Hotkey macros"), joined)
        XCTAssertTrue(joined.contains("code="), joined)
    }

    func testSaveWithoutPriorLoadStillPreservesCorruptMacros() {
        defaults.set(corrupt, forKey: HotkeyPreferences.macrosKey)
        HotkeyPreferences.saveMacros([], defaults: defaults)
        XCTAssertTrue(preservedCopies().contains(corrupt))
    }

    func testValidAndAbsentMacrosCreateNoQuarantine() {
        XCTAssertTrue(HotkeyManager.loadMacros(defaults: defaults).isEmpty)
        HotkeyPreferences.saveMacros(
            [HotkeyMacroAction(id: 0, keyCode: 1, modifiers: 256, kind: .insertText, argument: "a")],
            defaults: defaults
        )
        XCTAssertEqual(HotkeyManager.loadMacros(defaults: defaults).count, 1)
        XCTAssertTrue(preservedCopies().isEmpty)
    }

    func testWrongTypeValueIsPreserved() {
        defaults.set("a string where data belongs", forKey: HotkeyPreferences.macrosKey)
        _ = HotkeyManager.loadMacros(defaults: defaults)
        // `data(forKey:)` coerces nothing here, so the load sees nil; the string must still be kept.
        HotkeyPreferences.saveMacros([], defaults: defaults)
        let kept = defaults.dictionaryRepresentation()
            .contains { $0.key.hasPrefix("devtype.hotkeyMacros.unreadable") }
        XCTAssertTrue(kept)
    }

    func testAITransformMacroPersistsAlongsideLegacyInsertTextAndOpenURLMacros() throws {
        let snippetID = UUID()
        let saved: [HotkeyMacroAction] = [
            HotkeyMacroAction(id: 0, keyCode: 1, modifiers: 256, kind: .insertText, argument: "hello"),
            HotkeyMacroAction(id: 1, keyCode: 2, modifiers: 256, kind: .openURL, argument: "https://example.com"),
            HotkeyMacroAction(id: 2, keyCode: 3, modifiers: 768, kind: .aiTransform, argument: "proofread"),
            HotkeyMacroAction(
                id: 3,
                keyCode: 4,
                modifiers: 768,
                kind: .aiTransform,
                argument: AITransformHotkeyTarget.snippet(snippetID).argumentValue
            )
        ]

        HotkeyPreferences.saveMacros(saved, defaults: defaults)
        let loaded = HotkeyManager.loadMacros(defaults: defaults)
        XCTAssertEqual(loaded.count, 4)
        XCTAssertEqual(loaded[0].kind, .insertText)
        XCTAssertEqual(loaded[0].argument, "hello")
        XCTAssertEqual(loaded[1].kind, .openURL)
        XCTAssertEqual(loaded[1].argument, "https://example.com")
        XCTAssertEqual(loaded[2].kind, .aiTransform)
        XCTAssertEqual(loaded[2].argument, "proofread")
        XCTAssertEqual(loaded[3].kind, .aiTransform)
        XCTAssertEqual(loaded[3].argument, "snippet:\(snippetID.uuidString)")
    }

    func testLegacyMacroJSONWithoutAITransformStillDecodesCleanly() throws {
        let legacyJSON = """
        [
            {"id": 10, "keyCode": 12, "modifiers": 256, "kind": "insertText", "argument": "sig"},
            {"id": 11, "keyCode": 13, "modifiers": 256, "kind": "openURL", "argument": "https://devtype.app"}
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: HotkeyPreferences.macrosKey)

        let loaded = HotkeyManager.loadMacros(defaults: defaults)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].kind, .insertText)
        XCTAssertEqual(loaded[1].kind, .openURL)
        XCTAssertTrue(preservedCopies().isEmpty)
    }

    func testAIActionPaletteProjectionFiltersSavedCommandsByTitleTriggerAndBody() {
        let slackSnippet = SnippetModel(
            title: "Slack Update",
            triggerKeyword: ";slack",
            replacementText: "Rewrite as a concise team status update.",
            tags: ["comms"],
            aiTransform: AITransformKind.custom.rawValue
        )
        let items: [AIActionPaletteItem] = [
            .builtIn(.proofread),
            .savedSnippet(slackSnippet)
        ]

        let byTrigger = AIActionPaletteProjection(items: items, query: ";slack", localize: { $0 })
        XCTAssertEqual(byTrigger.items, [.savedSnippet(slackSnippet)])
        XCTAssertTrue(byTrigger.actions.isEmpty)

        let byTag = AIActionPaletteProjection(items: items, query: "comms", localize: { $0 })
        XCTAssertEqual(byTag.items, [.savedSnippet(slackSnippet)])

        let byBuiltIn = AIActionPaletteProjection(items: items, query: "proofread", localize: { $0 })
        XCTAssertEqual(byBuiltIn.items, [.builtIn(.proofread)])
        XCTAssertEqual(byBuiltIn.actions, [.proofread])
    }
}

