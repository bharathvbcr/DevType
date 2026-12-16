import Carbon
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class InlineKeyGuardrailsTests: XCTestCase {

    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-inline-key-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeTEGroup(in dir: URL, snippets: [[String: Any]]) throws {
        let plist: [String: Any] = [
            "name": "Form Snippets",
            "uuidString": UUID().uuidString,
            "snippetPlists": snippets
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))
    }

    // MARK: - TEImporter diagnostics

    func testTEImporterFlagsInlineKeyMacroAsDowngraded() throws {
        let dir = try makeTempDir("te-inline")
        try writeTEGroup(in: dir, snippets: [
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";form",
                "plainText": "Jane%key:tab%Doe",
                "label": "Full Name Form",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": Date(),
                "modificationDate": Date()
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";form"
                && $0.severity == .downgraded
                && $0.reason == .inlineKeyMacro
        })
        XCTAssertFalse(result.diagnostics.contains { $0.reason == .unsupportedKeyMacro })
    }

    func testTEImporterAllowsTrailingKeysWithoutKeyDiagnostics() throws {
        let dir = try makeTempDir("te-trailing")
        try writeTEGroup(in: dir, snippets: [
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";hello",
                "plainText": "Hello%key:enter%",
                "label": "Greeting",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": Date(),
                "modificationDate": Date()
            ],
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";nav",
                "plainText": "Item%key:left%%key:backspace%",
                "label": "Navigate Trailing",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": Date(),
                "modificationDate": Date()
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        XCTAssertEqual(result.snippetCount, 2)
        XCTAssertFalse(result.diagnostics.contains {
            $0.reason == .inlineKeyMacro || $0.reason == .unsupportedKeyMacro
        })
    }

    func testTEImporterFlagsUnsupportedKeyNames() throws {
        let dir = try makeTempDir("te-unsupported")
        try writeTEGroup(in: dir, snippets: [
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";badkey",
                "plainText": "Hello%key:f13%",
                "label": "Unsupported Key",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": Date(),
                "modificationDate": Date()
            ],
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";both",
                "plainText": "Jane%key:cmd+a%Doe",
                "label": "Inline And Unsupported",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": Date(),
                "modificationDate": Date()
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";badkey"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedKeyMacro
        })
        XCTAssertFalse(result.diagnostics.contains {
            $0.trigger == ";badkey" && $0.reason == .inlineKeyMacro
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";both"
                && $0.severity == .downgraded
                && $0.reason == .inlineKeyMacro
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";both"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedKeyMacro
        })
    }

    // MARK: - MacroParser & MacroRenderer inline key detection

    func testMacroRendererExposesInlineKeyState() {
        let inline = MacroRenderer.expand(content: "Jane%key:tab%Doe", clipboardText: "")
        XCTAssertTrue(inline.hasInlineKey)
        XCTAssertEqual(inline.trailingKeys, ["tab"])

        let leading = MacroRenderer.expand(content: "%key:tab%Doe", clipboardText: "")
        XCTAssertTrue(leading.hasInlineKey)

        let trailing = MacroRenderer.expand(content: "Hello%key:enter%", clipboardText: "")
        XCTAssertFalse(trailing.hasInlineKey)
        XCTAssertEqual(trailing.text, "Hello")
        XCTAssertEqual(trailing.trailingKeys, ["enter"])

        let multiTrailing = MacroRenderer.expand(content: "Hello%key:tab%%key:enter%", clipboardText: "")
        XCTAssertFalse(multiTrailing.hasInlineKey)
        XCTAssertEqual(multiTrailing.trailingKeys, ["tab", "enter"])

        let fillAfterKey = MacroRenderer.expand(
            content: "Jane%key:tab%%filltext:name=Last:default=Doe%",
            fillValues: [0: "Smith"],
            clipboardText: ""
        )
        XCTAssertTrue(fillAfterKey.hasInlineKey)

        let skippedAfterKey = MacroRenderer.expand(
            content: "Hello%key:enter%%fillpart:name=Extra:default=no%World%fillpartend%",
            fillValues: [0: "no"],
            clipboardText: ""
        )
        XCTAssertFalse(skippedAfterKey.hasInlineKey)
    }

    func testBackToBackKeyMacrosParseAsSeparateTokens() {
        XCTAssertEqual(MacroParser.parse("%key:tab%%key:enter%"), [.key("tab"), .key("enter")])
        XCTAssertEqual(MacroParser.parse("%clipboard%key:enter%"), [.clipboard, .key("enter")])
        XCTAssertEqual(MacroParser.parse("Hi%key:tab%%clipboard"), [.text("Hi"), .key("tab"), .clipboard])
        XCTAssertEqual(MacroParser.parse("%key:left%%key:backspace%"), [.key("left"), .key("backspace")])
        // Bodies other than a key name still read `%%` as an escaped percent.
        XCTAssertEqual(
            MacroParser.parse("%filltext:name=rate:default=50%% off%"),
            [.fillText(name: "rate", defaultValue: "50% off")]
        )
    }

    /// The import diagnostic (`MacroParser.hasInlineKey(in:)`) and the runtime refusal
    /// (`MacroRenderer.expand(...).hasInlineKey`) must agree on every snippet without optional
    /// fill parts, including tokens that render empty this time.
    func testImportDiagnosticAndRuntimeRefusalAgreeOnInlineKeys() {
        let cases: [(template: String, inline: Bool)] = [
            ("Jane%key:tab%Doe", true),
            ("%key:tab%%clipboard", true),
            ("%key:tab%%snippet:sig%", true),
            ("%key:tab%%filltext:name=Last%", true),
            ("%key:tab%%|", true),
            ("Hello%key:enter%", false),
            ("Hello%key:tab%%key:enter%", false),
            ("%clipboard%%key:enter%", false)
        ]
        for (template, inline) in cases {
            let tokens = MacroParser.parse(template)
            XCTAssertEqual(MacroParser.hasInlineKey(in: tokens), inline, "import diagnostic for \(template)")
            // An empty clipboard and an empty fill value used to slip past the runtime check,
            // which judged by rendered length, while the import diagnostic flagged them.
            let runtime = MacroRenderer.expand(content: template, fillValues: [0: ""], clipboardText: "")
            XCTAssertEqual(runtime.hasInlineKey, inline, "runtime refusal for \(template)")
        }

        // An optional part that is off is skipped at runtime; the static check cannot know
        // the user's choice, so it warns (a superset, never a subset, of runtime refusals).
        let optional = "Hello%key:enter%%fillpart:name=Extra:default=no%World%fillpartend%"
        XCTAssertTrue(MacroParser.hasInlineKey(in: MacroParser.parse(optional)))
        XCTAssertTrue(
            MacroRenderer.expand(content: optional, fillValues: [0: "yes"], clipboardText: "").hasInlineKey,
            "Switching the optional part on puts content after the key and must be refused"
        )
    }

    /// Non-TextExpander sources get the same warning before the user meets a refused expansion.
    func testEveryImporterFlagsInlineAndUnsupportedKeyMacros() throws {
        let dir = try makeTempDir("espanso")
        let yaml = """
        matches:
          - trigger: ":form"
            replace: "Jane%key:tab%Doe"
          - trigger: ":odd"
            replace: "Hi%key:hyperspace%"
          - trigger: ":ok"
            replace: "Hello%key:enter%"
        """
        let source = dir.appendingPathComponent("base.yml")
        try yaml.write(to: source, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: source)
        XCTAssertEqual(plan.kind, .espanso)
        let byTrigger = Dictionary(grouping: plan.result.diagnostics, by: \.trigger)
        XCTAssertEqual(byTrigger[":form"]?.map(\.reason), [.inlineKeyMacro])
        XCTAssertEqual(byTrigger[":form"]?.first?.severity, .downgraded)
        XCTAssertEqual(byTrigger[":odd"]?.map(\.reason), [.unsupportedKeyMacro])
        XCTAssertNil(byTrigger[":ok"], "A trailing supported key needs no warning")
    }

    func testKeyMacroDiagnosticsAreNotDuplicatedForTextExpanderSources() throws {
        let dir = try makeTempDir("te-dedupe")
        try writeTEGroup(in: dir, snippets: [[
            "uuidString": UUID().uuidString,
            "abbreviation": ";ff",
            "plainText": "Jane%key:tab%Doe",
            "label": "Form",
            "snippetType": 0,
            "abbreviationMode": 0,
            "creationDate": Date(),
            "modificationDate": Date()
        ]])
        let plan = try SnippetImporter.prepareImport(from: dir)
        XCTAssertEqual(plan.result.diagnostics.filter { $0.reason == .inlineKeyMacro }.count, 1)
    }

    func testInlineKeyRefusalMessageIsLocalizedInEveryTable() {
        let key = TextInjectionPipeline.inlineKeyRefusalMessageKey
        for language in AppLanguage.concreteCases {
            let value = LocalizationManager.stringTable(for: language)[key]
            XCTAssertFalse(value?.isEmpty ?? true, "\(language.rawValue) is missing \(key)")
        }
        XCTAssertNotEqual(TextInjectionPipeline.inlineKeyRefusalMessage, key)
        XCTAssertEqual(TextInjectionPipeline.inlineKeyRefusalMessage, LocalizationManager.shared.s(key))
    }

    // MARK: - TextInjectionPipeline refusal before trigger mutation (secret snippets)

    /// A secret is never typed segment by segment: a Tab between two pieces could carry the
    /// password into whatever field takes focus. A secret's value never lives in `SnippetModel`,
    /// so its text arrives pre-resolved, as it does from the vault.
    func testPipelineRefusesInlineKeySnippetWithoutErasingTriggerOrMutatingClipboard() throws {
        let harness = try InjectionHarness()
        let originalClipboard = "preserve-user-clipboard"
        harness.seedUserClipboard(originalClipboard)

        let trigger = ";form"
        let seededField = "prefix: \(trigger)"
        harness.seed(seededField)

        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: SnippetModel(title: "Form", triggerKeyword: trigger, replacementText: "", isSecret: true),
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            clipboardOverride: "",
            erasePlan: ErasePlan(text: trigger),
            preResolvedText: "JaneDoe",
            preResolvedSegments: [.text("Jane"), .key("tab"), .text("Doe")],
            trailingKeys: ["tab"],
            targetFocus: .resolved(harness.field),
            completion: { outcome = $0; finished = true }
        )
        harness.pump(in: self, timeout: 10, "inline key refusal to finish") { finished }

        // Every pipeline refusal is reported through `InjectRefusalKind.classify`'s sanitized
        // sentence (never raw prose), so that is what the outcome carries.
        XCTAssertEqual(outcome, .refused(PermissionCoordinator.sanitizedRefusalReason(
            TextInjectionPipeline.inlineKeyRefusalMessage,
            path: InjectRefusalKind.inlineKeyRefusalPath
        )))
        XCTAssertEqual(
            PermissionCoordinator.refusalKind(TextInjectionPipeline.inlineKeyRefusalMessage, path: InjectRefusalKind.inlineKeyRefusalPath),
            .inlineKeyMacro
        )
        XCTAssertEqual(harness.backspaces, 0, "Refused inline-key snippet must not erase the trigger")
        XCTAssertEqual(harness.chords, 0, "Refused inline-key snippet must not paste")
        XCTAssertEqual(harness.page.value(of: harness.field), seededField)
        XCTAssertEqual(harness.board.string(forType: .string), originalClipboard)
    }

    // MARK: - TextInjectionPipeline ordered inline key execution

    func testPipelineExpandsInlineKeySnippetSequentiallyAndPreservesClipboard() throws {
        let harness = try InjectionHarness()
        let originalClipboard = "preserve-user-clipboard"
        harness.seedUserClipboard(originalClipboard)

        let trigger = ";form"
        harness.seed("prefix: \(trigger)")

        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: SnippetModel(title: "Form", triggerKeyword: trigger, replacementText: "Jane%key:tab%Doe"),
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            clipboardOverride: "",
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { outcome = $0; finished = true }
        )
        harness.pump(in: self, timeout: 10, "inline key expansion to finish") { finished }

        XCTAssertEqual(outcome?.isConfirmedSuccess, true)
        XCTAssertEqual(harness.backspaces, trigger.count)
        XCTAssertEqual(harness.board.string(forType: .string), originalClipboard)
    }

    func testPipelineExpandsTrailingKeySnippetNormally() throws {
        let harness = try InjectionHarness()
        harness.seedUserClipboard()

        let trigger = ";hi"
        harness.seed("say: \(trigger)")

        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        harness.pipeline.inject(
            snippet: SnippetModel(title: "Hi", triggerKeyword: trigger, replacementText: "Hello%key:enter%"),
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            clipboardOverride: "",
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { outcome = $0; finished = true }
        )
        harness.pump(in: self, timeout: 10, "trailing key expansion to finish") { finished }

        XCTAssertEqual(outcome?.isConfirmedSuccess, true)
        XCTAssertEqual(harness.backspaces, trigger.count)
        XCTAssertEqual(harness.page.value(of: harness.field), "say: Hello")
    }

    // MARK: - PaletteMacros copy

    func testPaletteKeyTabAdvertisesInlineExecution() throws {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let tabDescriptor = try XCTUnwrap(PaletteMacroTable.all.first { $0.id == "key.tab" })
        XCTAssertEqual(tabDescriptor.token, "%key:tab%")
        XCTAssertTrue(
            tabDescriptor.keywords.lowercased().contains("next field"),
            "Macro Palette should advertise inline next-field tabbing for %key:tab%"
        )

        let loc = LocalizationManager()
        loc.language = .en
        let detail = tabDescriptor.detail(using: loc).lowercased()
        XCTAssertTrue(
            detail.contains("inline"),
            "Key macro detail should describe inline execution at this position: \(detail)"
        )
    }

    // MARK: - HIDKeyPoster trailing key code mapping

    func testTrailingKeyCodeMappingSupportsArrowsAndDeleteKeys() {
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "enter"), CGKeyCode(kVK_Return))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "return"), CGKeyCode(kVK_Return))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "tab"), CGKeyCode(kVK_Tab))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "escape"), CGKeyCode(kVK_Escape))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "esc"), CGKeyCode(kVK_Escape))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "space"), CGKeyCode(kVK_Space))

        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "left"), CGKeyCode(kVK_LeftArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "leftarrow"), CGKeyCode(kVK_LeftArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "right"), CGKeyCode(kVK_RightArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "rightarrow"), CGKeyCode(kVK_RightArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "up"), CGKeyCode(kVK_UpArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "uparrow"), CGKeyCode(kVK_UpArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "down"), CGKeyCode(kVK_DownArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "downarrow"), CGKeyCode(kVK_DownArrow))

        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "backspace"), CGKeyCode(kVK_Delete))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "delete"), CGKeyCode(kVK_Delete))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "forwarddelete"), CGKeyCode(kVK_ForwardDelete))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "fwddelete"), CGKeyCode(kVK_ForwardDelete))

        // Case-insensitivity
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "LEFT"), CGKeyCode(kVK_LeftArrow))
        XCTAssertEqual(HIDKeyPoster.keyCode(forTrailingKeyName: "BackSpace"), CGKeyCode(kVK_Delete))

        // Unsupported names remain nil
        XCTAssertNil(HIDKeyPoster.keyCode(forTrailingKeyName: "f13"))
        XCTAssertNil(HIDKeyPoster.keyCode(forTrailingKeyName: "cmd+a"))
        XCTAssertNil(HIDKeyPoster.keyCode(forTrailingKeyName: ""))
    }
}
