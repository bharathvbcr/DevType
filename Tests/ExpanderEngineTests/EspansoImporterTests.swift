import XCTest
@testable import ExpanderEngine

final class EspansoImporterTests: XCTestCase {

    private var fixtureRoot: URL {
        Bundle.module.resourceURL!
            .appendingPathComponent("Fixtures/espanso", isDirectory: true)
    }

    private var matchDir: URL {
        fixtureRoot.appendingPathComponent("match", isDirectory: true)
    }

    func testImportStaticMultilineWordTriggersAndCursor() throws {
        let result = try EspansoImporter.importFrom(matchDir)

        let base = try XCTUnwrap(result.groups.first { $0.name == "base" })
        let byTrigger = Dictionary(uniqueKeysWithValues: base.snippets.map { ($0.triggerKeyword, $0) })

        let hello = try XCTUnwrap(byTrigger[":hello"])
        XCTAssertEqual(hello.replacementText, "Hello World")
        XCTAssertEqual(hello.label, "Greeting")
        XCTAssertEqual(hello.title, "Greeting")
        XCTAssertFalse(hello.requireWordBoundary)

        let multi = try XCTUnwrap(byTrigger[":multi"])
        XCTAssertEqual(multi.replacementText, "Line one\nLine two\n")

        let word = try XCTUnwrap(byTrigger["ther"])
        XCTAssertEqual(word.replacementText, "there")
        XCTAssertTrue(word.requireWordBoundary)

        let sig = try XCTUnwrap(byTrigger[":sig"])
        let signature = try XCTUnwrap(byTrigger[":signature"])
        XCTAssertEqual(sig.replacementText, "Best regards")
        XCTAssertEqual(signature.replacementText, "Best regards")

        let cursor = try XCTUnwrap(byTrigger[":cursor"])
        XCTAssertEqual(cursor.replacementText, "code({{cursor}});")
    }

    func testTranslatesDateVarAndSkipsUntranslatedMustache() throws {
        let result = try EspansoImporter.importFrom(matchDir)
        let base = try XCTUnwrap(result.groups.first { $0.name == "base" })
        let byTrigger = Dictionary(uniqueKeysWithValues: base.snippets.map { ($0.triggerKeyword, $0) })

        let nowSnippet = try XCTUnwrap(byTrigger[":now"])
        XCTAssertEqual(nowSnippet.replacementText, "It's {{date:HH:mm}}")
        XCTAssertEqual(result.translatedDynamicCount, 1)

        XCTAssertNil(byTrigger[":barevar"])
        XCTAssertEqual(result.skippedVars, 1)
    }

    func testUnderscoreFileSkippedUnlessImported() throws {
        let result = try EspansoImporter.importFrom(matchDir)
        let allTriggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))

        // Reached via with_import.yml → imports: ./_private.yml
        XCTAssertTrue(allTriggers.contains(":secret"))
        XCTAssertTrue(allTriggers.contains(":public"))

        // No standalone group named "_private" from auto-load of underscore file alone
        // (matches live under the imported file's stem group).
        let privateGroup = result.groups.first { $0.name == "_private" }
        XCTAssertNotNil(privateGroup)
        XCTAssertEqual(privateGroup?.snippets.map(\.triggerKeyword), [":secret"])
    }

    func testImportSingleYAMLFile() throws {
        let file = matchDir.appendingPathComponent("base.yml")
        let result = try EspansoImporter.importFrom(file)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "base")
        XCTAssertGreaterThan(result.snippetCount, 0)
        XCTAssertTrue(result.groups[0].snippets.contains { $0.triggerKeyword == ":now" })
        XCTAssertFalse(result.groups[0].snippets.contains { $0.triggerKeyword == ":barevar" })
    }

    func testImportPackageUsesManifestTitle() throws {
        let pkg = fixtureRoot.appendingPathComponent("packages/sample-pkg", isDirectory: true)
        let result = try EspansoImporter.importFrom(pkg)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "Sample Package")
        XCTAssertEqual(result.groups[0].snippets.map(\.triggerKeyword), [":pkg"])
        XCTAssertEqual(result.snippetCount, 1)
    }

    func testImportCycleGuard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-cycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let a = dir.appendingPathComponent("a.yml")
        let b = dir.appendingPathComponent("b.yml")
        try """
        imports:
          - "./b.yml"
        matches:
          - trigger: ":a"
            replace: "A"
        """.write(to: a, atomically: true, encoding: .utf8)
        try """
        imports:
          - "./a.yml"
        matches:
          - trigger: ":b"
            replace: "B"
        """.write(to: b, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        let triggers = Set(result.groups.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(triggers, [":a", ":b"])
    }

    func testRunningAppCheckIsEspanso() {
        XCTAssertTrue(RunningAppCheck.isEspanso(bundleID: "com.federicoterzi.espanso", name: nil))
        XCTAssertTrue(RunningAppCheck.isEspanso(bundleID: nil, name: "Espanso"))
        XCTAssertFalse(RunningAppCheck.isEspanso(bundleID: "com.apple.TextEdit", name: "TextEdit"))
    }

    func testTranslatesFormAndFormFieldsToFillMacrosWithEscaping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-form-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try """
        matches:
          - trigger: ":greet"
            form: |
              Hey [[name]],
              Discount: [[discount]]
              [[notes]]
              Priority: [[priority]]
              Channel: [[channel]]
            form_fields:
              name:
                default: "World"
              discount:
                default: "50% off"
              notes:
                multiline: true
                default: "Line 1"
              priority:
                type: choice
                values:
                  - High
                  - Low
                default: High
              channel:
                type: list
                values: "Email\\nChat"
        """.write(to: dir.appendingPathComponent("forms.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        XCTAssertEqual(result.translatedDynamicCount, 1)
        XCTAssertEqual(result.skippedForm, 0)

        let snippet = try XCTUnwrap(result.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":greet" })
        let tokens = MacroParser.parse(snippet.replacementText)
        XCTAssertTrue(tokens.contains(.fillText(name: "name", defaultValue: "World")))
        XCTAssertTrue(tokens.contains(.fillText(name: "discount", defaultValue: "50% off")))
        XCTAssertTrue(tokens.contains(.fillArea(name: "notes", defaultValue: "Line 1")))
        XCTAssertTrue(tokens.contains(.fillPopup(name: "priority", options: ["High", "Low"], defaultValue: "High")))
        XCTAssertTrue(tokens.contains(.fillPopup(name: "channel", options: ["Email", "Chat"], defaultValue: "")))
    }

    func testTranslatesBuiltInVarsAndResolvesThroughEngine() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-vars-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try """
        matches:
          - trigger: ":tomorrow"
            replace: "Due {{d}}"
            vars:
              - name: d
                type: date
                params:
                  format: "%Y-%m-%d"
                  offset: 86400
          - trigger: ":clip"
            replace: "Link: {{c}}"
            vars:
              - name: c
                type: clipboard
          - trigger: ":rand"
            replace: "{{r}}"
            vars:
              - name: r
                type: random
                params:
                  choices:
                    - "alpha"
                    - "beta"
          - trigger: ":pick"
            replace: "Env: {{env}}"
            vars:
              - name: env
                type: choice
                params:
                  values:
                    - "Staging"
                    - "Production"
          - trigger: ":echo"
            replace: "Host: {{host}}"
            vars:
              - name: host
                type: echo
                params:
                  echo: "example.com"
        """.write(to: dir.appendingPathComponent("vars.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        XCTAssertEqual(result.snippetCount, 5)
        XCTAssertEqual(result.translatedDynamicCount, 5)
        XCTAssertEqual(result.skippedVars, 0)

        let byTrigger = Dictionary(uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) })

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0)!)

        let tomorrow = try XCTUnwrap(byTrigger[":tomorrow"])
        XCTAssertEqual(tomorrow.replacementText, "Due {{date:yyyy-MM-dd:+1d}}")
        let resolvedTomorrow = DynamicTemplateEngine.shared.resolve(tomorrow.replacementText, currentDate: fixedDate, environment: env)
        XCTAssertEqual(resolvedTomorrow.text, "Due 2023-11-15")

        let clip = try XCTUnwrap(byTrigger[":clip"])
        XCTAssertEqual(clip.replacementText, "Link: {{clipboard}}")
        let resolvedClip = DynamicTemplateEngine.shared.resolve(clip.replacementText, clipboardText: "https://devtype.app", environment: env)
        XCTAssertEqual(resolvedClip.text, "Link: https://devtype.app")

        let rand = try XCTUnwrap(byTrigger[":rand"])
        XCTAssertEqual(rand.replacementText, "{{random:alpha|beta}}")
        let resolvedRand = DynamicTemplateEngine.shared.resolve(rand.replacementText, environment: env)
        XCTAssertTrue(["alpha", "beta"].contains(resolvedRand.text))

        let pick = try XCTUnwrap(byTrigger[":pick"])
        let pickTokens = MacroParser.parse(pick.replacementText)
        XCTAssertTrue(pickTokens.contains(.fillPopup(name: "env", options: ["Staging", "Production"], defaultValue: "")))

        let echo = try XCTUnwrap(byTrigger[":echo"])
        XCTAssertEqual(echo.replacementText, "Host: example.com")
    }

    func testSkipsShellScriptRegexHtmlUnknownVarsWithSeparateCounters() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-skips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sentinel = dir.appendingPathComponent("must-not-exist")
        try """
        matches:
          - trigger: ":ok"
            replace: "ok"
          - trigger: ":sh"
            replace: "{{out}}"
            vars:
              - name: out
                type: shell
                params:
                  cmd: "touch '\(sentinel.path)'"
          - trigger: ":sc"
            replace: "{{out}}"
            vars:
              - name: out
                type: script
                params:
                  args: ["python3", "-c", "print(1)"]
          - trigger: ":unk"
            replace: "{{x}}"
            vars:
              - name: x
                type: unknown_ext
          - trigger: ":unres"
            replace: "Hi {{missing_var}}"
          - regex: ":re(?P<n>\\\\d+)"
            replace: "num"
          - trigger: ":html"
            html: "<b>bold</b>"
        """.write(to: dir.appendingPathComponent("mixed.yml"), atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(dir)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertEqual(result.skippedVars, 4)
        XCTAssertEqual(result.skippedRegex, 1)
        XCTAssertEqual(result.skippedHtml, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "Shell vars must never execute during import")
    }
}
